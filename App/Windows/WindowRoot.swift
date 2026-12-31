import SwiftUI
import UIKit

/// Holds a window's model for the life of its scene. The first window gets the model the app starts with at once, so
/// nothing waits for the scene to be known.
@MainActor final class WindowSeat: ObservableObject {
    let center: AppCenter
    @Published private(set) var model: AppModel
    private weak var scene: UIWindowScene?
    init(_ center: AppCenter) { self.center = center; model = center.freshWindow() }

    func found(_ scene: UIWindowScene) {
        guard scene !== self.scene else { return }
        self.scene = scene
        // iPadOS can take the scene of a waiting window away and give it back: its state is still here.
        let kept = center.seat(model, in: scene)
        if kept !== model { model = kept }
        Task {
            await kept.arrive()
            // The active notification can precede discovery of this scene. Only this now
            // identified foreground scene may remove its own switcher cover.
            if scene.activationState == .foregroundActive, kept.scene === scene { await kept.becomeActive() }
        }
    }
}

/// One window of the app.
struct WindowRoot: View {
    @StateObject private var seat: WindowSeat
    init(center: AppCenter) { _seat = StateObject(wrappedValue: WindowSeat(center)) }
    var body: some View {
        WindowContent(model: seat.model, found: { seat.found($0) }).id(ObjectIdentifier(seat.model))
    }
}

/// The window's content and everything that must outlive a lock, which rebuilds the screens inside.
private struct WindowContent: View {
    let model: AppModel
    let found: (UIWindowScene) -> Void
    @Environment(\.scenePhase) private var phase

    var body: some View {
        RootView().id(model.presentationID)
            .environmentObject(model)
            .environment(\.corners, model.corners)
            .modifier(PrivateRealm(model: model))
            .modifier(StatusBarClearance())
            .focusedSceneObject(model)
            .modifier(AppTint())
            .background { Anchors(model: model, found: found) }
            .task { model.center.watchApp(); await model.start() }
            .onOpenURL { url in if url.isFileURL { model.used(); model.openIncoming(url) } }
            .onChange(of: phase) { _, phase in
                switch phase {
                case .active: Task { await model.becomeActive() }
                case .inactive: model.sceneInactive()
                case .background: model.sceneBackground()
                @unknown default: model.sceneBackground()
                }
            }
            .onChange(of: model.inVault) { _, _ in model.center.updateFaceDownLock() }
    }
}

private struct PrivateRealm: ViewModifier {
    let model: AppModel
    func body(content: Content) -> some View { content.environment(\.privateRealm, model.inVault) }
}

/// Its own view, so a new accent redraws it and not the whole app.
private struct AppTint: ViewModifier {
    func body(content: Content) -> some View { content.tint(Design.accent) }
}

/// Invisible helpers that need the window: the corners, the appearance, capture, the panic swipe and the monitor.
private struct Anchors: View {
    let model: AppModel
    let found: (UIWindowScene) -> Void
    var body: some View {
        ZStack {
            SceneFinder(found: found) { model.used() }
            CornerAnchor(model: model).ignoresSafeArea()
            AppearanceApplier()
            KeyboardHealer()
            CaptureObserver { model.center.captureChanged() }
            PanicGesture(enabled: model.inVault || model.unlockPrompt) { model.panicLock() }
            AppHUD(monitoring: model.hardwareMonitor)
            TouchDots(on: model.showTouches && !model.inVault && !model.unlockPrompt)
        }
        .accessibilityHidden(true)
    }
}

/// Finds the window's scene, and notices the first touch of every gesture in it: of windows side by side iPadOS does
/// not say which one is being used.
private struct SceneFinder: UIViewRepresentable {
    let found: (UIWindowScene) -> Void
    let used: () -> Void
    func makeUIView(context: Context) -> FinderView { let view = FinderView(); view.found = found; view.touches.used = used; return view }
    func updateUIView(_ view: FinderView, context: Context) { view.found = found; view.touches.used = used }
    static func dismantleUIView(_ view: FinderView, coordinator: ()) { view.touches.view?.removeGestureRecognizer(view.touches) }

    final class FinderView: UIView {
        var found: (UIWindowScene) -> Void = { _ in }
        let touches = TouchNotice()
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false; isHidden = true }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            touches.view?.removeGestureRecognizer(touches)
            guard let window else { return }
            window.addGestureRecognizer(touches)
            // After the current update: another model can take this one's place.
            if let scene = window.windowScene { Task { @MainActor [weak self] in self?.found(scene) } }
        }
    }
    /// Sees that a finger or pointer came down, and never recognizes anything.
    final class TouchNotice: UIGestureRecognizer {
        var used: () -> Void = {}
        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { used(); state = .failed }
        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    }
}
