import Darwin
import os
import SwiftUI
import UIKit

/// The optional hardware monitor: processor, memory and heat in a small window of its own above everything,
/// at the bottom leading corner. Read-only: touches go through it.
struct AppHUD: UIViewRepresentable {
    let monitoring: Bool

    func makeUIView(context: Context) -> AnchorView { AnchorView() }
    func updateUIView(_ view: AnchorView, context: Context) { view.monitor(monitoring) }
    static func dismantleUIView(_ view: AnchorView, coordinator: ()) { view.monitor(false) }

    @MainActor final class AnchorView: UIView {
        private var hud: MonitorWindow?
        private var enabled = false

        override func didMoveToWindow() { super.didMoveToWindow(); synchronize() }
        override func layoutSubviews() { super.layoutSubviews(); hud?.place() }
        func monitor(_ enabled: Bool) {
            guard self.enabled != enabled else { return }
            self.enabled = enabled; synchronize()
        }
        private func synchronize() {
            guard enabled, let host = window, let scene = host.windowScene else { hud?.close(); hud = nil; return }
            if hud?.windowScene === scene { return }
            hud?.close()
            hud = MonitorWindow(host: host, scene: scene)
        }
    }
}

/// Just as big as its label. Never key, and too small to have a say in the status bar.
@MainActor private final class MonitorWindow: PinnedWindow {
    private let monitor = HardwareMonitor.shared
    private let samplingLease = UUID()
    private weak var host: UIWindow?
    private var keyboard = CGRect.zero
    private var observers: [NSObjectProtocol] = []

    init(host: UIWindow, scene: UIWindowScene) {
        self.host = host
        super.init(windowScene: scene)
        windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        let content = UIHostingController(rootView: MonitorLabel(monitor: monitor) { [weak self] size in self?.label = size })
        content.view.backgroundColor = .clear
        content.safeAreaRegions = []
        rootViewController = content
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIScene.didEnterBackgroundNotification, object: scene, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.sample(false) } },
            center.addObserver(forName: UIScene.didActivateNotification, object: scene, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.sample(true) } },
            center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
                let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
                MainActor.assumeIsolated { self?.keyboard = frame; self?.place(animated: true) }
            },
            center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keyboard = .zero; self?.place(animated: true) }
            }
        ]
        place()
        isHidden = false
        sample(scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive)
    }
    private func sample(_ enabled: Bool) { monitor.observe(samplingLease, enabled: enabled) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override var canBecomeKey: Bool { false }

    private var label = CGSize(width: 230, height: 28) { didSet { if label != oldValue { place() } } }

    /// Bottom leading, above the home indicator, and above the keyboard when that would cover it.
    func place(animated: Bool = false) {
        guard let host, host.bounds.width > 0 else { return }
        let bounds = CGRect(origin: host.frame.origin, size: host.bounds.size), insets = host.safeAreaInsets
        let x = host.effectiveUserInterfaceLayoutDirection == .rightToLeft ? bounds.maxX - insets.right - 10 - label.width : bounds.minX + insets.left + 10
        var target = CGRect(x: x, y: bounds.maxY - max(6, insets.bottom) - label.height, width: label.width, height: label.height)
        if target.intersects(keyboard) { target.origin.y = max(bounds.minY + insets.top, keyboard.minY - 6 - label.height) }
        pin(at: target, animated ? { Design.Motion.animate(.move, $0) } : nil)
    }
    func close() {
        sample(false)
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        isHidden = true; rootViewController = nil
    }
}

private struct MonitorLabel: View {
    let monitor: HardwareMonitor
    let resized: (CGSize) -> Void
    var body: some View {
        let reading = monitor.reading
        HStack(spacing: 10) {
            part("cpu", reading.cpu.map { "\($0)%" } ?? "–", value: Double(reading.cpu ?? 0), tint: (reading.cpu ?? 0) > 600 ? .orange : .white)
            part("memorychip", reading.memory.map { Format.bytes(Int64($0)) } ?? "–", value: Double(reading.memory ?? 0), tint: reading.lowMemory ? .orange : .white)
            part(reading.heat.symbol, reading.heat.title, value: 0, tint: reading.heat.tint)
        }
        .font(.caption2.weight(.semibold).monospacedDigit())
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.black.opacity(0.68), in: Capsule())
        .fixedSize()
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { resized($0) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Hardware usage monitor")
        .accessibilityValue(reading.spoken)
        .accessibilityIdentifier("app.hardwareMonitor")
    }
    private func part(_ symbol: String, _ text: String, value: Double, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(tint.opacity(0.8)).contentTransition(.symbolEffect(.replace))
            RollingText(text, value: value).foregroundStyle(tint)
        }
    }
}

/// Samples every two seconds while the app is on the screen.
@MainActor @Observable final class HardwareMonitor {
    static let shared = HardwareMonitor()
    enum Heat: Equatable {
        case cool, warm, hot, critical
        var title: String { switch self { case .cool: "Cool"; case .warm: "Warm"; case .hot: "Hot"; case .critical: "Critical" } }
        var symbol: String { switch self { case .cool: "thermometer.low"; case .warm: "thermometer.medium"; case .hot, .critical: "thermometer.high" } }
        var tint: Color { switch self { case .cool: .white; case .warm: .yellow; case .hot: .orange; case .critical: .red } }
    }
    struct Reading: Equatable {
        /// Percent of one core, as Xcode shows it.
        var cpu: Int?
        /// Bytes this process holds.
        var memory: UInt64?
        /// Less than a tenth of what iPadOS allows is left.
        var lowMemory = false
        var heat = Heat.cool
        var spoken: String {
            "Processor " + (cpu.map { "\($0) percent" } ?? "unknown") + ", RAM " + (memory.map { Format.bytes(Int64($0)) } ?? "unknown") + ", " + heat.title
        }
    }
    private(set) var reading = Reading()
    @ObservationIgnored private var sampling: Task<Void, Never>?
    @ObservationIgnored private var previous: (cpu: UInt64, wall: UInt64)?

    /// Each visible window owns one idempotent lease. Process CPU, memory and heat are
    /// measured once, not once per scene; the final background/close cancels the timer.
    @ObservationIgnored private(set) var clients: Set<UUID> = []
    func observe(_ client: UUID, enabled: Bool) {
        if enabled { clients.insert(client) } else { clients.remove(client) }
        guard !clients.isEmpty else { sampling?.cancel(); sampling = nil; previous = nil; return }
        guard sampling == nil else { return }
        sampling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.sample()
                try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(300))
            }
        }
    }
    private func sample() {
        var next = Reading(cpu: reading.cpu, heat: Self.heat)
        let now = mach_absolute_time()
        if let ticks = Self.processorTicks() {
            if let previous, ticks >= previous.cpu, now > previous.wall {
                next.cpu = Int(min(10_000, Double(ticks - previous.cpu) / Double(now - previous.wall) * 100).rounded())
            }
            previous = (ticks, now)
        }
        next.memory = DeviceBudget.footprint()
        if let memory = next.memory { next.lowMemory = UInt64(os_proc_available_memory()) < memory / 9 }
        if reading != next { reading = next }
    }
    private static var heat: Heat {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: .cool
        case .fair: .warm
        case .serious: .hot
        case .critical: .critical
        @unknown default: .cool
        }
    }
    /// User and system time of every thread, finished ones included, in `mach_absolute_time` units.
    private static func processorTicks() -> UInt64? {
        var info = task_absolutetime_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_absolutetime_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_ABSOLUTETIME_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.total_user &+ info.total_system : nil
    }
}
