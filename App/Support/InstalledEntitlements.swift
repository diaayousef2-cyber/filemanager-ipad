import Foundation
import Security

/// The entitlements of the app that is really running: this one when installed directly, LiveContainer when it is
/// a guest. Asked from the system, not read from a file of ours.
enum InstalledEntitlements {
    static let moreMemory = "com.apple.developer.kernel.increased-memory-limit"
    static let largerAddressSpace = "com.apple.developer.kernel.extended-virtual-addressing"

    /// Nil when the system would not say. The two functions are public on the Mac only, so they are looked up.
    static func holds(_ name: String) -> Bool? {
        typealias Create = @convention(c) (UnsafeRawPointer?) -> UnsafeRawPointer?
        typealias Copy = @convention(c) (UnsafeRawPointer, CFString, UnsafeMutablePointer<UnsafeRawPointer?>?) -> UnsafeRawPointer?
        guard let library = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW) else { return nil }
        defer { dlclose(library) }
        guard let create = dlsym(library, "SecTaskCreateFromSelf"), let copy = dlsym(library, "SecTaskCopyValueForEntitlement"),
              let task = unsafeBitCast(create, to: Create.self)(nil) else { return nil }
        defer { Unmanaged<AnyObject>.fromOpaque(task).release() }
        var failure: UnsafeRawPointer?
        let value = unsafeBitCast(copy, to: Copy.self)(task, name as CFString, &failure)
        if let failure { Unmanaged<AnyObject>.fromOpaque(failure).release() }
        guard let value else { return failure == nil ? false : nil }
        return (Unmanaged<AnyObject>.fromOpaque(value).takeRetainedValue() as? NSNumber)?.boolValue ?? false
    }
}
