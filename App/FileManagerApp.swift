import SwiftUI
import FileManagerCore

@main
struct FileManagerApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup { AppRoot(model: model) }
            .commands { FileCommands() }
    }
}

/// The window's content and everything that must outlive a lock, which rebuilds the screens inside.
private struct AppRoot: View {
    let model: AppModel
    @Environment(\.scenePhase) private var phase

    var body: some View {
        RootView().id(model.presentationID)
            .environmentObject(model)
            .environment(\.vaultLock, model.vaultLockCommand)
            .modifier(StatusBarClearance())
            .focusedSceneObject(model)
            .modifier(AppTint())
            .background { Anchors(model: model) }
            .task { await model.start() }
            .onOpenURL { url in if url.isFileURL { model.openIncoming(url) } }
            .modifier(LifecycleEvents(model: model, phase: phase))
    }
}

/// Its own view, so a new accent redraws it and not the whole app.
private struct AppTint: ViewModifier {
    func body(content: Content) -> some View { content.tint(Design.accent) }
}

/// Invisible helpers that need the window: the corners, the appearance, capture, the panic swipe and the monitor.
private struct Anchors: View {
    let model: AppModel
    var body: some View {
        ZStack {
            CornerAnchor(model: model).ignoresSafeArea()
            AppearanceApplier()
            CaptureObserver { model.captureChanged() }
            PanicGesture(enabled: model.inVault || model.unlockPrompt) { model.panicLock() }
            AppHUD(monitoring: model.hardwareMonitor).frame(width: 0, height: 0)
        }
        .accessibilityHidden(true)
    }
}

/// The scene's phases, and the same moments told by UIKit: inside another app's process either may be missing
/// or late. Every handler can be called twice.
private struct LifecycleEvents: ViewModifier {
    let model: AppModel
    let phase: ScenePhase
    func body(content: Content) -> some View {
        content
            .onChange(of: phase) { _, phase in
                switch phase {
                case .active: Task { await model.becomeActive() }
                case .inactive: model.sceneInactive()
                case .background: model.sceneBackground()
                @unknown default: model.sceneBackground()
                }
            }
            .onReceive(notes(UIApplication.didBecomeActiveNotification)) { _ in Task { await model.becomeActive() } }
            .onReceive(notes(UIApplication.willResignActiveNotification)) { _ in model.sceneInactive() }
            .onReceive(notes(UIApplication.didEnterBackgroundNotification)) { _ in model.sceneBackground() }
            .onReceive(notes(UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in model.privacyLock() }
            .onReceive(notes(UIApplication.userDidTakeScreenshotNotification)) { _ in
                if model.inVault { model.showToast("iPadOS saved a screenshot to Photos. Remove it there if it shows private content.", symbol: "exclamationmark.triangle.fill") }
            }
            .onChange(of: model.inVault) { _, _ in model.updateFaceDownLock() }
    }
    private func notes(_ name: Notification.Name) -> NotificationCenter.Publisher { NotificationCenter.default.publisher(for: name) }
}
