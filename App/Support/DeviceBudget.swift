import Foundation

/// How much memory and how many decoders each kind of work may take on this device.
enum DeviceBudget {
    static let highMemory = ProcessInfo.processInfo.physicalMemory >= 12 * 1024 * 1_048_576
    static let thumbnailBytes = (highMemory ? 384 : 96) * 1_048_576
    static let imageBytes = (highMemory ? 160 : 64) * 1_048_576
    static let documentBytes = (highMemory ? 256 : 64) * 1_048_576
    static let thumbnailJobs = highMemory ? 4 : 2
}
