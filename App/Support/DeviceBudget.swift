import Darwin
import FileManagerCore
import Foundation
import os

/// How much memory and how many decoders each kind of work may take here. The only place that decides it.
///
/// Counted from what iPadOS lets this process use, not from what the iPad has: the limit is much lower than the
/// memory built in, and depends on the entitlements of the app that was really installed (LiveContainer's own when
/// this app runs inside it).
enum DeviceBudget {
    /// The most this process may ever hold; nil where iPadOS does not tell (Simulator).
    static let processLimit: Int? = {
        let available = os_proc_available_memory()
        return available > 0 ? available + Int(footprint() ?? 0) : nil
    }()
    private static let limit = processLimit ?? MemoryShare.guess(physical: ProcessInfo.processInfo.physicalMemory)

    static let thumbnailBytes = bytes(96, 384)
    static let thumbnailJobs = count(2, 4)
    /// Decoded pictures of one live thumbnail. More of them means sharper loops.
    static let livePixels = bytes(ThumbnailPlan.smallLivePixelBudget / 1_048_576, ThumbnailPlan.livePixelBudget / 1_048_576)
    /// The loops kept ready: about sixteen of the largest.
    static let loopBytes = bytes(48, 384)
    /// One picture or one document read whole. Asked at each use: a file must not take the last of the memory.
    static var imageBytes: Int { momentary(64, 160) }
    static var documentBytes: Int { momentary(64, 256) }

    /// Web pages kept alive. Each runs in a process of the system with a limit of its own, so here the memory built
    /// in is the right measure, not this process's share.
    static let webPages = BrowserResidency.limit(physicalMemory: ProcessInfo.processInfo.physicalMemory)

    /// Megabytes for a cache or pool: `least` in a small process, `most` in a roomy one, in between in proportion.
    static func bytes(_ least: Int, _ most: Int) -> Int { MemoryShare.scaled(least, most, limit: limit) * 1_048_576 }
    static func count(_ least: Int, _ most: Int) -> Int { MemoryShare.scaled(least, most, limit: limit) }

    private static func momentary(_ least: Int, _ most: Int) -> Int {
        MemoryShare.momentary(least: least * 1_048_576, most: bytes(least, most), available: processLimit == nil ? nil : os_proc_available_memory())
    }

    /// Bytes this process holds, as iPadOS counts them against the limit.
    static func footprint() -> UInt64? { taskInfo()?.phys_footprint }
    /// The size of the address space iPadOS gave this process.
    static func addressSpace() -> UInt64? {
        guard let info = taskInfo(), info.max_address > info.min_address else { return nil }
        return info.max_address - info.min_address
    }
    private static func taskInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}

/// The arithmetic of `DeviceBudget`, apart from the device so it can be tested.
enum MemoryShare {
    private static let gigabyte = 1_073_741_824
    /// All budgets at their largest are about 1.3 GB together: at home in 4 GB, too much in 2.
    static let small = 2 * gigabyte, roomy = 4 * gigabyte

    static func scaled(_ least: Int, _ most: Int, limit: Int) -> Int {
        guard limit > small else { return least }
        guard limit < roomy else { return most }
        return least + Int(Double(most - least) * Double(limit - small) / Double(roomy - small))
    }
    /// A quarter of what is free now, never under `least`: a small file still opens when memory is short.
    static func momentary(least: Int, most: Int, available: Int?) -> Int {
        guard let available else { return most }
        return min(most, max(least, available / 4))
    }
    /// iPadOS gives an app about a third of the memory unless it is entitled to more.
    static func guess(physical: UInt64) -> Int { Int(min(physical / 3, UInt64(Int.max))) }
}
