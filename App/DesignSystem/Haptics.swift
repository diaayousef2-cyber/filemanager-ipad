import UIKit

/// Every tap the app gives back. iPad itself has no motor: Apple Pencil Pro and the Magic Keyboard's
/// trackpad play these, so nothing may depend on being felt.
@MainActor enum Haptics {
    private static let selection = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)

    /// A value stepped, or the choice moved.
    static func select() { selection.selectionChanged() }
    /// Something snapped, was picked up, or crossed the point where letting go does something.
    static func tap() { light.impactOccurred() }
    static func lift() { medium.impactOccurred() }
    /// Something shut at once: locking.
    static func thud() { rigid.impactOccurred() }
    static func success() { notification.notificationOccurred(.success) }
    static func warning() { notification.notificationOccurred(.warning) }
    static func failure() { notification.notificationOccurred(.error) }
}
