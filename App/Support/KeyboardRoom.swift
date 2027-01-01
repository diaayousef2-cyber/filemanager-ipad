import SwiftUI
import UIKit
import FileManagerCore

/// Measures how much of the view it lies behind the keyboard covers. The window's own room for the keyboard could stay after
/// a change of apps; this one is measured again whenever the window comes and goes, and is none once no keyboard shows.
struct KeyboardProbe: UIViewRepresentable {
    /// The address being edited: from there to a field of the page the same keyboard may stay without a word.
    var address: UUID?
    /// All that is covered, and the same while something on the page itself is typed in (not the address, a sheet or a question).
    let report: (_ height: CGFloat, _ page: CGFloat) -> Void

    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ view: ProbeView, context: Context) {
        view.report = report
        if view.address != address { view.address = address; view.measureSoon(after: 0.12) }
    }

    final class ProbeView: UIView {
        var report: (CGFloat, CGFloat) -> Void = { _, _ in }
        var address: UUID?
        /// Where it stands, in the space of its screen; nil while there is none.
        private var keyboard: CGRect?
        private weak var screen: UIScreen?
        private var told = CGSize.zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(changed(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
            center.addObserver(self, selector: #selector(gone), name: UIResponder.keyboardWillHideNotification, object: nil)
            center.addObserver(self, selector: #selector(settled), name: UIResponder.keyboardDidShowNotification, object: nil)
            center.addObserver(self, selector: #selector(left(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
            center.addObserver(self, selector: #selector(returned(_:)), name: UIScene.didActivateNotification, object: nil)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layoutSubviews() { super.layoutSubviews(); measureSoon() }
        /// Not in the middle of SwiftUI's own update.
        func measureSoon(after delay: Double = 0) { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.measure() } }

        @objc private func changed(_ note: Notification) {
            keyboard = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            screen = note.object as? UIScreen
            measure()
        }
        @objc private func gone() { keyboard = nil; measure() }
        @objc private func settled() { measure() }
        /// Out of sight there is no keyboard. One that comes back with the app says so.
        @objc private func left(_ note: Notification) { if note.object as? UIScene === window?.windowScene { gone() } }
        @objc private func returned(_ note: Notification) {
            guard let window, note.object as? UIScene === window.windowScene else { return }
            if window.focusedView == nil { keyboard = nil }
            measureSoon()
        }

        private func measure() {
            var next = CGSize.zero
            if let keyboard, let window {
                let space = (screen ?? window.screen).coordinateSpace
                next.height = KeyboardOverlap.height(keyboard: convert(keyboard, from: space), view: bounds, screen: convert(space.bounds, from: space))
                if next.height > 0, let field = window.rootViewController?.view.focusedView, !(field is AddressTextView),
                   // Files beside the browser have fields of their own.
                   bounds.intersects(field.convert(field.bounds, to: self)) { next.width = next.height }
            }
            guard next != told else { return }
            told = next
            report(next.height, next.width)
        }
    }
}

extension UIView {
    /// The view being typed in, in here.
    var focusedView: UIView? { isFirstResponder ? self : subviews.lazy.compactMap(\.focusedView).first }
}

/// Screens and sheets that leave the room for the keyboard to the system kept it after a change of apps with the keyboard up:
/// half of them stayed empty, with nothing but gray where the keyboard had been. When the window returns the keyboard is taken away and
/// asked for again, so that it really shows; where that cannot be, everything is told that it has gone.
struct KeyboardHealer: UIViewRepresentable {
    func makeUIView(context: Context) -> HealerView { HealerView() }
    func updateUIView(_ view: HealerView, context: Context) {}
    static func dismantleUIView(_ view: HealerView, coordinator: ()) { view.healing?.cancel() }

    final class HealerView: UIView {
        /// A keyboard shows; one did when the window was left; and something was heard of it since.
        private var up = false, wasUp = false, heard = false
        /// The app was out of sight, not only behind the Control Center or beside another app.
        private var wasAway = false
        var healing: Task<Void, Never>?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false; isHidden = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(changed(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
            center.addObserver(self, selector: #selector(gone), name: UIResponder.keyboardWillHideNotification, object: nil)
            center.addObserver(self, selector: #selector(leaving(_:)), name: UIScene.willDeactivateNotification, object: nil)
            center.addObserver(self, selector: #selector(left(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
            center.addObserver(self, selector: #selector(coming(_:)), name: UIScene.willEnterForegroundNotification, object: nil)
            center.addObserver(self, selector: #selector(returned(_:)), name: UIScene.didActivateNotification, object: nil)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        @objc private func changed(_ note: Notification) {
            heard = true
            guard let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue, let screen = note.object as? UIScreen ?? window?.screen else { return }
            // The low bar beside a real keyboard is none.
            up = frame.height > 120 && frame.minY < screen.bounds.maxY - 120
        }
        @objc private func gone() {
            heard = true; up = false
            if let toned { KeyInput(toned)?.look = .default; self.toned = nil }
        }
        /// The field that says the look of its keyboard for now.
        private weak var toned: UIView?

        private func own(_ note: Notification) -> Bool { window.map { note.object as? UIScene === $0.windowScene } ?? false }
        @objc private func leaving(_ note: Notification) { if own(note) { healing?.cancel(); wasUp = wasUp || up } }
        @objc private func left(_ note: Notification) { if own(note) { wasUp = wasUp || up; heard = false; wasAway = true } }
        /// What was said while the app was out of sight may not have reached every screen.
        @objc private func coming(_ note: Notification) { if own(note) { heard = false } }
        @objc private func returned(_ note: Notification) {
            guard own(note) else { return }
            let away = wasAway
            wasAway = false
            guard wasUp else { return }
            wasUp = false
            if away { healing?.cancel(); healing = Task { [weak self] in await self?.bringBack() }; return }
            guard !heard else { return }
            healing?.cancel()
            healing = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(600))
                    guard let self, !self.heard else { return }
                    if let field = self.window?.focusedView {
                        // Still typed in: the keyboard is asked for again, and says where it stands.
                        field.reloadInputViews()
                        try await Task.sleep(for: .milliseconds(400))
                        guard !self.heard else { return }
                        field.resignFirstResponder()
                    }
                    if !self.heard { self.tellGone() }
                } catch {}
            }
        }

        /// What iPadOS says of the keyboard after a change of apps cannot be believed: it can stand there in name only.
        private func bringBack() async {
            func rest(_ milliseconds: Int) async -> Bool { (try? await Task.sleep(for: .milliseconds(milliseconds))) != nil && window != nil }
            guard await rest(350), let window else { return }
            if let field = window.focusedView, let keys = KeyInput(field) {
                // An empty keyboard for a moment, then the real one: the field stays the one that is typed in.
                let own = keys.input
                UIView.performWithoutAnimation { keys.input = UIView(); field.reloadInputViews() }
                let there = await rest(120)
                keys.input = own
                heard = false; up = false
                // Out of sight the app is drawn in both looks, and the keyboard could come back in the wrong one. The field says
                // which until that keyboard goes: given back at once, it turned dark again.
                if keys.look == .default { keys.look = window.traitCollection.userInterfaceStyle == .dark ? .dark : .light; toned = field }
                field.reloadInputViews()
                // Left again meanwhile: the same once more at the next return.
                guard there else { wasUp = true; return }
                guard field.isFirstResponder else { return }
                guard await rest(700) else { return }
                if up || HardwareKeyboard.attached { return }
                field.resignFirstResponder()
            } else {
                // A page lets go of its field, and only a finger may give it back.
                if let field = window.focusedView, field is any UITextInput { field.resignFirstResponder() }
            }
            guard await rest(300) else { return }
            if up || !heard { tellGone(); up = false }
        }
        /// The fields whose keyboard can be changed.
        private struct KeyInput {
            let view: UIView
            init?(_ view: UIView) { guard view is UITextField || view is UITextView else { return nil }; self.view = view }
            @MainActor var input: UIView? {
                get { (view as? UITextField)?.inputView ?? (view as? UITextView)?.inputView }
                nonmutating set { (view as? UITextField)?.inputView = newValue; (view as? UITextView)?.inputView = newValue }
            }
            @MainActor var look: UIKeyboardAppearance {
                get { (view as? UITextField)?.keyboardAppearance ?? (view as? UITextView)?.keyboardAppearance ?? .default }
                nonmutating set { (view as? UITextField)?.keyboardAppearance = newValue; (view as? UITextView)?.keyboardAppearance = newValue }
            }
        }

        private func tellGone() {
            guard let window, !Self.typing(besides: window.windowScene) else { return }
            let screen = window.screen, end = CGRect(x: 0, y: screen.bounds.maxY, width: screen.bounds.width, height: 0)
            let info: [AnyHashable: Any] = [UIResponder.keyboardFrameBeginUserInfoKey: NSValue(cgRect: end), UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: end),
                                           UIResponder.keyboardAnimationDurationUserInfoKey: 0.0, UIResponder.keyboardAnimationCurveUserInfoKey: 0,
                                           UIResponder.keyboardIsLocalUserInfoKey: true]
            for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification] {
                NotificationCenter.default.post(name: name, object: screen, userInfo: info)
            }
        }
        /// Another window of the app has the keyboard.
        private static func typing(besides own: UIWindowScene?) -> Bool {
            UIApplication.shared.connectedScenes.contains { scene in
                guard let scene = scene as? UIWindowScene, scene !== own, scene.activationState == .foregroundActive else { return false }
                return scene.windows.contains { $0.focusedView != nil }
            }
        }
    }
}
