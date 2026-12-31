import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// How much of a view's lower edge the keyboard covers. All rectangles are in the view's own space.
public enum KeyboardOverlap {
    /// Nothing for a keyboard that is put away, floats, is split or was moved up. `least`: what is always left of the view.
    public static func height(keyboard: CGRect, view: CGRect, screen: CGRect, least: CGFloat = 160) -> CGFloat {
        guard [keyboard.minX, keyboard.minY, keyboard.width, keyboard.height].allSatisfy(\.isFinite), keyboard.height > 0, view.height > least,
              keyboard.width >= screen.width * 0.9, keyboard.maxY >= screen.maxY - 1, keyboard.minX < view.maxX, keyboard.maxX > view.minX else { return 0 }
        return max(0, min(view.maxY - keyboard.minY, view.height - least))
    }
}
