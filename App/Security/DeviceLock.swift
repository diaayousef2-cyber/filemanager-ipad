import Darwin
import Foundation

/// Whether the iPad itself was locked since the last look. The system counts its own lock signal also while the app
/// rests, so a lock that happened meanwhile is seen on the return, before anything private is shown again.
/// (`protectedDataWillBecomeUnavailable`, some seconds after the lock, tells an app that still runs.)
@MainActor final class DeviceLock {
    static let shared = DeviceLock()
    private typealias Register = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<Int32>) -> UInt32
    private typealias Check = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> UInt32
    private var token: Int32?, check: Check?

    private init() {
        let anywhere = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let register = dlsym(anywhere, "notify_register_check"), let look = dlsym(anywhere, "notify_check") else { return }
        var made: Int32 = 0
        guard unsafeBitCast(register, to: Register.self)("com.apple.springboard.lockcomplete", &made) == 0 else { return }
        token = made; check = unsafeBitCast(look, to: Check.self)
        // The first answer is always yes.
        _ = happened()
    }
    /// True once for all locks since the last call.
    func happened() -> Bool {
        guard let token, let check else { return false }
        var changed: Int32 = 0
        return check(token, &changed) == 0 && changed != 0
    }
}
