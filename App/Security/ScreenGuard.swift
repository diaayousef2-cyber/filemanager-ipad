import UIKit

/// Leaves private screens black in screenshots, recordings and mirroring.
///
/// iPadOS has no public way to do this, but it does it for its own password fields: such a field's layer carries a
/// mask (`CALayer.disableUpdateMask`, private) that takes it and everything inside it out of captured pictures,
/// while the screen shows it as always. The same mask goes on the layer of every window here. Nothing is moved into
/// another view or layer, so state, playback, focus, the keyboard and touches cannot notice, and what a window shows
/// later (sheets, popovers, menus, full-screen covers) is inside it.
///
/// The mask is read from a password field at run time instead of being assumed. Without the property nothing
/// happens at all, and the screenshot warning stays as it was.
@MainActor final class ScreenGuard {
    enum Support: Equatable {
        /// The system's own password field uses it on this iPadOS.
        case confirmed
        /// The property is there, but the password field did not show it: used with the usual value, not vouched for.
        case unconfirmed
        case missing
    }
    static let shared = ScreenGuard()

    private(set) var active = false
    /// Whether a window belongs to one that shows the private library (or its passcode screen); set by `AppCenter`.
    var guards: @MainActor (UIWindow) -> Bool = { _ in true }
    private var mask: UInt32 = 0
    private var probed: Support?
    /// Windows with the mask, and what their layer had before.
    private let covered = NSMapTable<UIWindow, NSNumber>.weakToStrongObjects()
    private var observers: [NSObjectProtocol] = []
    private var release: Task<Void, Never>?

    private static let key = "disableUpdateMask"
    /// What password fields have carried for years: out of screenshots and out of recordings.
    private static let usual: UInt32 = 1 << 1 | 1 << 4
    /// Sheets, zooms and fades of the closing library are gone by then.
    private static let farewell = Duration.seconds(1)

    /// Asked again until the password field confirms it, which may take a window on screen.
    var support: Support {
        if probed == .confirmed || probed == .missing { return probed! }
        let result = Self.probe()
        mask = result.mask; probed = result.support
        return result.support
    }

    /// `showing`: the private library or its passcode screen is on screen. Coming on is immediate, before the first
    /// private picture is drawn. Going off waits for the last one to leave, unless the switch itself was turned off.
    func update(showing: Bool, wanted: Bool) {
        if showing, wanted {
            release?.cancel(); release = nil
            cover()
            // A window that went back to My Files beside one that stays: after its last private picture has left.
            if covered.keyEnumerator().allObjects.contains(where: { ($0 as? UIWindow).map { !guards($0) } ?? false }) { farewell(all: false) }
        } else if !wanted {
            uncover()
        } else if active, release == nil {
            farewell(all: true)
        }
    }
    private func farewell(all: Bool) {
        release = Task { [weak self] in
            do { try await Task.sleep(for: Self.farewell) } catch { return }
            if all { self?.uncover() } else { self?.uncoverPublic() }
        }
    }
    private func uncoverPublic() {
        release = nil
        for case let window as UIWindow in covered.keyEnumerator().allObjects where !guards(window) {
            if let before = covered.object(forKey: window) { Self.write(before.uint32Value, to: window.layer) }
            covered.removeObject(forKey: window)
        }
    }

    private func cover() {
        guard support != .missing else { return }
        if !active {
            active = true
            // Windows that appear later: full-screen web video, the hardware monitor, the system's own helpers.
            observers = [UIWindow.didBecomeVisibleNotification, UIWindow.didBecomeKeyNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                    // UIKit posts these on the main thread; without a queue the mask is there before the window is drawn.
                    guard Thread.isMainThread, let window = note.object as? UIWindow else { return }
                    MainActor.assumeIsolated { self?.cover(window) }
                }
            }
        }
        for scene in UIApplication.shared.connectedScenes { (scene as? UIWindowScene)?.windows.forEach(cover) }
    }
    private func cover(_ window: UIWindow) {
        // The neutral cover says nothing and has to stay visible in the app switcher's picture.
        guard active, covered.object(forKey: window) == nil, !PrivacyShield.shared.owns(window), guards(window) else { return }
        let before = Self.read(window.layer) ?? 0
        Self.write(before | mask, to: window.layer)
        covered.setObject(NSNumber(value: before), forKey: window)
    }
    private func uncover() {
        release?.cancel(); release = nil
        guard active else { return }
        active = false
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        for case let window as UIWindow in covered.keyEnumerator().allObjects {
            if let before = covered.object(forKey: window) { Self.write(before.uint32Value, to: window.layer) }
        }
        covered.removeAllObjects()
    }

    // MARK: The undocumented part

    private static func probe() -> (support: Support, mask: UInt32) {
        let test = CALayer()
        // Asked first: a layer accepts any unknown key without complaint, so writing alone would prove nothing.
        guard test.responds(to: NSSelectorFromString(key)), test.responds(to: NSSelectorFromString("setDisableUpdateMask:")) else { return (.missing, 0) }
        write(usual, to: test)
        guard read(test) == usual else { return (.missing, 0) }
        write(0, to: test)
        guard read(test) == 0 else { return (.missing, 0) }

        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 80, height: 30))
        field.text = "0"
        field.isSecureTextEntry = false; field.isSecureTextEntry = true
        field.layoutIfNeeded()
        let found = masks(in: field.layer, depth: 0)
        return found == 0 ? (.unconfirmed, usual) : (.confirmed, found)
    }
    private static func masks(in layer: CALayer, depth: Int) -> UInt32 {
        let own = read(layer) ?? 0
        guard depth < 6 else { return own }
        return (layer.sublayers ?? []).reduce(own) { $0 | masks(in: $1, depth: depth + 1) }
    }
    // Only called where the property exists (`probe`, or `cover` after it).
    private static func read(_ layer: CALayer) -> UInt32? { (layer.value(forKey: key) as? NSNumber)?.uint32Value }
    private static func write(_ value: UInt32, to layer: CALayer) { layer.setValue(NSNumber(value: value), forKey: key) }
}

extension AppModel {
    func screenshotTaken() {
        guard inVault else { return }
        if ScreenGuard.shared.active, ScreenGuard.shared.support == .confirmed {
            showToast("iPadOS saved a screenshot to Photos. This library should be black in it.", symbol: "eye.slash.fill")
        } else {
            showToast("iPadOS saved a screenshot to Photos. Remove it there if it shows private content.", symbol: "exclamationmark.triangle.fill")
        }
    }
}
