// Long work of the library must never hold the few threads all of Swift's tasks share.
import Foundation

extension VaultChecks {
    /// Every file being encrypted stands still, more of them than the computer has cores. The library must list
    /// all the same: the encryption may only wait on threads of its own.
    static func importThreadChecks(_ base: URL) async {
        let cores = ProcessInfo.processInfo.activeProcessorCount, gate = Gate()
        defer { StorageFaults.hook = nil }
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let store = VaultStore(root: base.appendingPathComponent("Private", isDirectory: true), keys: MemoryDeviceKeyStore())
            try await store.setup(passcode: "2468")
            let sources = try (0..<8).map { index -> URL in
                let url = base.appendingPathComponent("file \(index).bin")
                try LibraryFixture.bytes(3_000, index).write(to: url)
                return url
            }
            StorageFaults.hook = { step in if case .write = step { gate.pass() } }
            let imports = (0..<(cores / 4 + 2)).map { _ in Task { try await store.importFiles(sources, parent: nil).items.count } }
            // A thread of the system: with every shared one taken, no task could tell.
            let watcher = Thread {
                let deadline = Date().addingTimeInterval(3)
                while gate.waiting < cores, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
                let listed = DispatchSemaphore(value: 0)
                Task { _ = try await store.list(parent: nil); listed.signal() }
                gate.open(answered: listed.wait(timeout: .now() + 5) == .success)
            }
            watcher.start()
            var count = 0
            for task in imports { count += try await task.value }
            expect(gate.held >= cores, "only \(gate.held) files stood still at once")
            expect(gate.answered, "listing waited for \(gate.held) files that were being encrypted")
            expect(count == imports.count * sources.count, "\(count) files were imported")
            await store.lock()
        } catch { expect(false, "import threads: \(error)") }
        print("IMPORT_THREADS held=\(gate.held)")
    }
    private final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private var closed = true, inside = 0, most = 0, result = false
        var waiting: Int { condition.withLock { inside } }
        var held: Int { condition.withLock { most } }
        var answered: Bool { condition.withLock { result } }
        func pass() {
            condition.lock(); defer { condition.unlock() }
            inside += 1; most = max(most, inside)
            while closed { condition.wait() }
            inside -= 1
        }
        func open(answered: Bool) { condition.withLock { closed = false; result = answered; condition.broadcast() } }
    }
}
