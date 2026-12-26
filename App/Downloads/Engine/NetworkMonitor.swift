import Foundation
import FileManagerCore
#if canImport(Network)
import Network
#endif

/// Whether the device has a network path downloads may use, and a way to wait for one.
final class NetworkMonitor: @unchecked Sendable {
    static let shared = NetworkMonitor()
    private let lock = NSLock()
    private var satisfied = true
    private var expensive = false
    /// Whether downloads may use cellular data and personal hotspots (the person's setting).
    private var expensiveAllowed = true
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var path = ""
    private var moves = 0
    private var listener: (@Sendable () -> Void)?
    #if canImport(Network)
    private let monitor = NWPathMonitor()
    #endif

    private init() {
        #if canImport(Network)
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces.map(\.name).joined(separator: ",")
            self?.update(satisfied: path.status == .satisfied, expensive: path.isExpensive, path: interfaces)
        }
        monitor.start(queue: DispatchQueue(label: "downloads.network", qos: .utility))
        #endif
    }
    /// A path downloads may use: connected, and not cellular or a hotspot when those are off.
    var online: Bool { lock.withLock { usable } }
    /// Connected only through cellular or a hotspot while downloads may not use them.
    var waitingForWiFi: Bool { lock.withLock { satisfied && expensive && !expensiveAllowed } }
    /// Counts moves to another network: connections made before one usually hang.
    var generation: Int { lock.withLock { moves } }
    private var usable: Bool { satisfied && (expensiveAllowed || !expensive) }

    /// Called (on any thread) whenever the answers above may have changed.
    func onChange(_ action: (@Sendable () -> Void)?) { lock.withLock { listener = action } }

    func allowExpensive(_ allowed: Bool) { change { $0.expensiveAllowed = allowed } }
    func update(satisfied: Bool, expensive: Bool, path: String) {
        change {
            if $0.path != path, !$0.path.isEmpty { $0.moves += 1 }
            $0.satisfied = satisfied; $0.expensive = expensive; $0.path = path
        }
    }
    private func change(_ update: (NetworkMonitor) -> Void) {
        let (resumed, tell): ([CheckedContinuation<Void, Never>], (@Sendable () -> Void)?) = lock.withLock {
            update(self)
            guard usable else { return ([], listener) }
            defer { waiters.removeAll() }
            return (Array(waiters.values), listener)
        }
        resumed.forEach { $0.resume() }
        tell?()
    }

    func waitUntilOnline() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready: Bool = lock.withLock {
                    if usable || Task.isCancelled { return true }
                    waiters[id] = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let waiting = lock.withLock { waiters.removeValue(forKey: id) }
            waiting?.resume()
        }
    }
}
