import SwiftUI
import UIKit
import Combine
import Darwin

/// The optional diagnostics window is strictly read-only. Lock controls live in the
/// actual layout of each screen, never in a window above sheets or navigation bars.
struct AppHUD: UIViewRepresentable {
    let monitoring: Bool

    func makeUIView(context: Context) -> AnchorView { AnchorView() }
    func updateUIView(_ view: AnchorView, context: Context) { view.monitor(monitoring) }
    static func dismantleUIView(_ view: AnchorView, coordinator: ()) { view.removeHUD() }

    @MainActor final class AnchorView: UIView {
        private var hud: UIWindow?
        private var controller: HUDController?
        private var enabled = false

        override func didMoveToWindow() { super.didMoveToWindow(); synchronize() }
        func monitor(_ enabled: Bool) {
            guard self.enabled != enabled else { return }
            self.enabled = enabled; synchronize()
        }
        private func synchronize() {
            guard enabled, let host = window, let scene = host.windowScene else { removeHUD(); return }
            if hud?.windowScene === scene { return }
            removeHUD()
            let controller = HUDController(host: host), overlay = DiagnosticsWindow(windowScene: scene)
            overlay.backgroundColor = .clear
            overlay.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
            overlay.rootViewController = controller
            self.controller = controller; hud = overlay
            // Never make key: keyboard, focus and all touches belong to the app or its sheets.
            overlay.isHidden = false
            controller.startMonitoring()
        }
        func removeHUD() {
            controller?.stopMonitoring()
            hud?.isHidden = true; hud?.rootViewController = nil; hud = nil; controller = nil
        }
    }
}

@MainActor private final class DiagnosticsWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

@MainActor private final class HUDController: UIViewController {
    private let diagnostics = UILabel()
    private var enabled = false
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
        view.addSubview(diagnostics)
        let safe = view.safeAreaLayoutGuide
        let bottom = diagnostics.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -4)
        diagnosticsBottom = bottom
        NSLayoutConstraint.activate([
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

    func startMonitoring() {
        loadViewIfNeeded()
        enabled = true
        beginTimer(); positionDiagnostics()
    }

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
