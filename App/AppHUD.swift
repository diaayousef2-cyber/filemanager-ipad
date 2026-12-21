import SwiftUI
import UIKit
import Combine
import Darwin

/// One window per app scene, above every app sheet and full-screen player.
/// Only the lock region receives touches; the diagnostics label never intercepts them.
struct AppHUD: View {
    @EnvironmentObject private var model: AppModel
    let stage: MediaStage
    let live: StageLive
    @State private var controlsVisible = true
    @State private var covering = false
    var body: some View {
        HUDAnchor(owner: ObjectIdentifier(model), lockVisible: model.inVault && !model.obscured,
                  lockDrawn: !covering || controlsVisible,
                  lockID: covering ? "player.lock" : (model.destination == .browser ? "browser.lock" : "library.lock"),
                  monitoring: model.hardwareMonitor,
                  lock: { model.lock() })
            .equatable()
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            // A PiP drag publishes continuously. The HUD only needs the transition
            // between shown and hidden player controls, not every finger movement.
            .onReceive(stage.$state.map(\.covering).removeDuplicates()) { if covering != $0 { covering = $0 } }
            .onReceive(live.$controlsVisible.removeDuplicates()) { if controlsVisible != $0 { controlsVisible = $0 } }
    }
}

private struct HUDAnchor: UIViewRepresentable, Equatable {
    let owner: ObjectIdentifier
    var lockVisible: Bool
    var lockDrawn: Bool
    var lockID: String
    var monitoring: Bool
    var lock: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner == rhs.owner && lhs.lockVisible == rhs.lockVisible && lhs.lockDrawn == rhs.lockDrawn &&
            lhs.lockID == rhs.lockID && lhs.monitoring == rhs.monitoring
    }
    func makeUIView(context: Context) -> AnchorView { AnchorView() }
    func updateUIView(_ view: AnchorView, context: Context) {
        view.configure(lockVisible: lockVisible, lockDrawn: lockDrawn, lockID: lockID, monitoring: monitoring, lock: lock)
    }
    static func dismantleUIView(_ view: AnchorView, coordinator: ()) { view.removeHUD() }
}

@MainActor private final class AnchorView: UIView {
    private var hud: HUDWindow?
    private var controller: HUDController?
    private var lockVisible = false, lockDrawn = true, monitoring = false
    private var lockID = "library.lock"
    private var lock: (() -> Void)?

    override func didMoveToWindow() { super.didMoveToWindow(); synchronize() }

    func configure(lockVisible: Bool, lockDrawn: Bool, lockID: String, monitoring: Bool, lock: @escaping () -> Void) {
        self.lockVisible = lockVisible; self.lockDrawn = lockDrawn; self.lockID = lockID
        self.monitoring = monitoring; self.lock = lock
        synchronize()
    }

    private func synchronize() {
        guard let host = window, let scene = host.windowScene, lockVisible || monitoring else { removeHUD(); return }
        if hud?.windowScene !== scene { removeHUD() }
        if hud == nil {
            let controller = HUDController(host: host)
            let overlay = HUDWindow(windowScene: scene)
            overlay.backgroundColor = .clear
            overlay.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
            overlay.rootViewController = controller
            overlay.controller = controller
            self.controller = controller; hud = overlay
            // Do not make key. Keyboard, presentation and focus belong to the app window.
            overlay.isHidden = false
        }
        controller?.configure(lockVisible: lockVisible, lockDrawn: lockDrawn,
                              lockID: lockID, monitoring: monitoring, lock: lock)
    }

    func removeHUD() {
        controller?.stopMonitoring()
        hud?.isHidden = true; hud?.rootViewController = nil; hud = nil; controller = nil
    }
}

@MainActor private final class HUDWindow: UIWindow {
    weak var controller: HUDController?
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let button = controller?.lockButton, !button.isHidden, button.isEnabled else { return nil }
        let local = button.convert(point, from: self)
        guard button.bounds.contains(local) else { return nil }
        return button
    }
}

@MainActor private final class HUDController: UIViewController {
    let lockButton = UIButton(type: .system)
    private let diagnostics = UILabel()
    private var lock: (() -> Void)?
    private var enabled = false
    private var drawn = true
    private var previous: (cpu: UInt64, wall: UInt64)?
    private var timer: Timer?
    private weak var host: UIWindow?
    private var diagnosticsBottom: NSLayoutConstraint?
    private var keyboardFrame: CGRect?
    private var observers: [NSObjectProtocol] = []

    init(host: UIWindow) { self.host = host; super.init(nibName: nil, bundle: nil) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("Use init(host:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isOpaque = false
        lockButton.translatesAutoresizingMaskIntoConstraints = false
        lockButton.accessibilityLabel = "Lock library"
        lockButton.addTarget(self, action: #selector(closeVault), for: .touchUpInside)
        diagnostics.translatesAutoresizingMaskIntoConstraints = false
        diagnostics.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        diagnostics.textColor = .white
        diagnostics.textAlignment = .center
        diagnostics.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        diagnostics.layer.cornerRadius = 7
        diagnostics.clipsToBounds = true
        diagnostics.isUserInteractionEnabled = false
        diagnostics.isAccessibilityElement = true
        diagnostics.accessibilityLabel = "Hardware usage monitor"
        diagnostics.accessibilityIdentifier = "app.hardwareMonitor"
        view.addSubview(lockButton); view.addSubview(diagnostics)
        let safe = view.safeAreaLayoutGuide
        let bottom = diagnostics.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -4)
        diagnosticsBottom = bottom
        NSLayoutConstraint.activate([
            lockButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
            lockButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -10),
            lockButton.widthAnchor.constraint(equalToConstant: 44),
            lockButton.heightAnchor.constraint(equalToConstant: 44),
            diagnostics.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 6),
            bottom,
            diagnostics.heightAnchor.constraint(equalToConstant: 20)
        ])
        observers = [
            NotificationCenter.default.addObserver(forName: UIScene.didEnterBackgroundNotification, object: host?.windowScene, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopTimer() }
            },
            NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: host?.windowScene, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.beginTimer() }
            },
            NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: host?.windowScene?.screen, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.keyboardWillChange(note) }
            },
            NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillHideNotification, object: host?.windowScene?.screen, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.keyboardWillChange(note, hiding: true) }
            }
        ]
    }

    func configure(lockVisible: Bool, lockDrawn: Bool, lockID: String, monitoring: Bool, lock: (() -> Void)?) {
        loadViewIfNeeded(); self.lock = lock
        lockButton.isHidden = !lockVisible; lockButton.isEnabled = lockVisible
        lockButton.accessibilityIdentifier = lockID
        if lockButton.configuration == nil || drawn != lockDrawn {
            drawn = lockDrawn
            var configuration = UIButton.Configuration.plain()
            configuration.image = lockDrawn ? UIImage(systemName: "lock.fill") : nil
            configuration.baseForegroundColor = .label
            configuration.background.cornerRadius = 22
            configuration.background.backgroundColor = lockDrawn ? UIColor.secondarySystemBackground.withAlphaComponent(0.85) : .clear
            if lockButton.configuration != nil, !UIAccessibility.isReduceMotionEnabled {
                UIView.transition(with: lockButton, duration: 0.16, options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]) {
                    self.lockButton.configuration = configuration
                }
            } else { lockButton.configuration = configuration }
        }
        // Keep the same 44-point action, including VoiceOver, when movie chrome fades.
        lockButton.isAccessibilityElement = lockVisible
        diagnostics.isHidden = !monitoring
        if enabled != monitoring {
            enabled = monitoring
            if monitoring { beginTimer(); positionDiagnostics() }
            else { stopTimer(); diagnostics.text = nil; diagnostics.accessibilityValue = nil }
        }
    }

    @objc private func closeVault() { lock?() }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if enabled { positionDiagnostics() }
    }

    private func keyboardWillChange(_ note: Notification, hiding: Bool = false) {
        keyboardFrame = hiding ? .zero : (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        guard enabled else { return }
        positionDiagnostics()
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
        let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 0
        guard duration > 0, !UIAccessibility.isReduceMotionEnabled else { view.layoutIfNeeded(); return }
        UIView.animate(withDuration: duration, delay: 0,
                       options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState, .allowUserInteraction]) {
            self.view.layoutIfNeeded()
        }
    }

    /// The keyboard is a separate system window. Move only if its actual rectangle
    /// would cover the label; an undocked keyboard elsewhere leaves the HUD alone.
    private func positionDiagnostics() {
        guard let host, let screen = host.windowScene?.screen, let bottom = diagnosticsBottom else { return }
        let keyboard = keyboardFrame.map { view.convert($0, from: screen.coordinateSpace) }
            ?? view.convert(host.keyboardLayoutGuide.layoutFrame, from: host)
        let safe = view.safeAreaLayoutGuide.layoutFrame
        let normal = CGRect(x: safe.minX + 6, y: safe.maxY - 24, width: diagnostics.intrinsicContentSize.width, height: 20)
        let shift = normal.intersects(keyboard) ? max(0, min(safe.height - 28, normal.maxY - keyboard.minY + 4)) : 0
        if bottom.constant != -4 - shift { bottom.constant = -4 - shift }
    }

    private func beginTimer() {
        guard enabled, timer == nil, let scene = host?.windowScene, scene.activationState != .background, scene.activationState != .unattached else { return }
        sample()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    private func stopTimer() { timer?.invalidate(); timer = nil; previous = nil }
    func stopMonitoring() {
        enabled = false; stopTimer()
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
    }

    private func sample() {
        guard enabled else { return }
        let now = mach_absolute_time()
        var cpuInfo = task_absolutetime_info_data_t()
        var cpuCount = mach_msg_type_number_t(MemoryLayout<task_absolutetime_info_data_t>.size / MemoryLayout<integer_t>.size)
        let cpuResult = withUnsafeMutablePointer(to: &cpuInfo) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(cpuCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_ABSOLUTETIME_INFO), $0, &cpuCount)
            }
        }
        var cpuText = "CPU —"
        if cpuResult == KERN_SUCCESS {
            let ticks = cpuInfo.total_user &+ cpuInfo.total_system
            if let previous, ticks >= previous.cpu, now > previous.wall {
                let percent = Double(ticks - previous.cpu) / Double(now - previous.wall) * 100
                cpuText = "CPU \(Int(min(10_000, max(0, percent)).rounded()))%"
            }
            previous = (ticks, now)
        }
        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let memoryResult = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        let ram = memoryResult == KERN_SUCCESS ? "\(vm.phys_footprint / 1_048_576) MiB" : "—"
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "Cool"
        case .fair: thermal = "Warm"
        case .serious: thermal = "Hot"
        case .critical: thermal = "Critical"
        @unknown default: thermal = "—"
        }
        let text = "  \(cpuText) · RAM \(ram) · \(thermal)  "
        if diagnostics.text != text {
            diagnostics.text = text
            diagnostics.accessibilityValue = text.trimmingCharacters(in: .whitespaces)
        }
    }
}
