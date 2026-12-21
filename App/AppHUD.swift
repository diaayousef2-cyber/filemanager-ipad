import SwiftUI
import UIKit
import Darwin

/// One window per app scene, above every app sheet and full-screen player.
/// Only the lock region receives touches; the diagnostics label never intercepts them.
struct AppHUD: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: MediaStage
    @ObservedObject var live: StageLive
    var body: some View {
        HUDAnchor(lockVisible: model.inVault && !model.obscured,
                  lockDrawn: !stage.state.covering || live.controlsVisible,
                  lockID: stage.state.covering ? "player.lock" : (model.destination == .browser ? "browser.lock" : "library.lock"),
                  monitoring: model.hardwareMonitor,
                  lock: { model.lock() })
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }
}

private struct HUDAnchor: UIViewRepresentable {
    var lockVisible: Bool
    var lockDrawn: Bool
    var lockID: String
    var monitoring: Bool
    var lock: () -> Void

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
        guard let scene = window?.windowScene, lockVisible || monitoring else { removeHUD(); return }
        if hud?.windowScene !== scene { removeHUD() }
        if hud == nil {
            let controller = HUDController()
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
    private var observers: [NSObjectProtocol] = []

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
        diagnostics.accessibilityLabel = "Hardware usage monitor"
        diagnostics.accessibilityIdentifier = "app.hardwareMonitor"
        view.addSubview(lockButton); view.addSubview(diagnostics)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            lockButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
            lockButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -10),
            lockButton.widthAnchor.constraint(equalToConstant: 44),
            lockButton.heightAnchor.constraint(equalToConstant: 44),
            diagnostics.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 6),
            diagnostics.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -4),
            diagnostics.heightAnchor.constraint(equalToConstant: 20)
        ])
        observers = [
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopTimer() }
            },
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.beginTimer() }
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
            lockButton.configuration = configuration
        }
        lockButton.isAccessibilityElement = lockVisible && lockDrawn
        diagnostics.isHidden = !monitoring
        if enabled != monitoring {
            enabled = monitoring
            if monitoring { beginTimer() } else { stopTimer(); diagnostics.text = nil }
        }
    }

    @objc private func closeVault() { lock?() }

    private func beginTimer() {
        guard enabled, timer == nil, UIApplication.shared.applicationState != .background else { return }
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
        let ram = memoryResult == KERN_SUCCESS ? "\(vm.phys_footprint / 1_048_576) MB" : "—"
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "Cool"
        case .fair: thermal = "Warm"
        case .serious: thermal = "Hot"
        case .critical: thermal = "Critical"
        @unknown default: thermal = "—"
        }
        let text = "  \(cpuText) · RAM \(ram) · \(thermal)  "
        if diagnostics.text != text { diagnostics.text = text }
    }
}
