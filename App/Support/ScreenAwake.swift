import UIKit

/// Keeps the iPad from locking itself while long work runs in front: its lock closes the private library, and a backup
/// of an hour would be lost with it. Each kind of work says for itself whether it needs the screen.
@MainActor enum ScreenAwake {
    enum Reason: Hashable { case downloads, files, restore }
    private static var reasons = Set<Reason>()
    static func set(_ reason: Reason, _ needed: Bool) {
        if needed { reasons.insert(reason) } else { reasons.remove(reason) }
        let awake = !reasons.isEmpty
        if UIApplication.shared.isIdleTimerDisabled != awake { UIApplication.shared.isIdleTimerDisabled = awake }
    }
}
