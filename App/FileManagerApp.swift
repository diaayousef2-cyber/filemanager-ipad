import SwiftUI
import FileManagerCore

@main
struct FileManagerApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            RootView().id(model.presentationID).environmentObject(model)
                .environment(\.vaultLock, model.vaultLockCommand)
                .modifier(StatusBarClearance())
                .focusedSceneObject(model)
                .modifier(AppTint())
                // Outside the rebuilt tree: the corners stay put when the library locks.
                .background { CornerAnchor(model: model).ignoresSafeArea().accessibilityHidden(true) }
                .background { AppearanceApplier() }
                .task { await model.start() }
                .onOpenURL { url in if url.isFileURL { model.openIncoming(url) } }
                .onChange(of: phase) { _, phase in
                    switch phase {
                    case .active: Task { await model.becomeActive() }
                    case .inactive: model.sceneInactive()
                    case .background: model.sceneBackground()
                    @unknown default: model.sceneBackground()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in model.sceneInactive() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in model.sceneBackground() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in model.privacyLock() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
                    if model.inVault { model.notice = "iPadOS saved a screenshot. Remove it from Photos if it contains private content." }
                }
                .background { CaptureObserver { model.captureChanged() } }
                .background { PanicGesture(enabled: model.inVault || model.unlockPrompt) { model.panicLock() } }
                .onChange(of: model.inVault) { _, _ in model.updateFaceDownLock() }
        }
        .commands { FileCommands() }
    }
}

/// Its own view, so a new accent redraws it and not the whole app.
private struct AppTint: ViewModifier {
    func body(content: Content) -> some View { content.tint(Design.accent) }
}
