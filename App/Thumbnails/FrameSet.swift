import SwiftUI
import UIKit

/// The frames of a live tile, small and decoded, and how long each one shows.
final class FrameSet: NSObject, @unchecked Sendable {
    let frames: [CGImage]
    let interval: Double
    init(frames: [CGImage], interval: Double) { self.frames = frames; self.interval = interval }
    var cost: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
}

/// A poster satisfies a still request, but is only a placeholder for a live
/// request. Conversely, a still picker need not retain an entire flipbook.
struct ThumbnailSeed {
    let image: UIImage?
    let frames: FrameSet?
    let complete: Bool
    static let empty = Self(image: nil, frames: nil, complete: false)

    static func resolve(live: Bool, still: @autoclosure () -> UIImage?, loop: @autoclosure () -> FrameSet?,
                        placeholder: @autoclosure () -> UIImage?) -> Self {
        if live {
            if let set = loop() { return .init(image: nil, frames: set, complete: true) }
            return .init(image: still() ?? placeholder(), frames: nil, complete: false)
        }
        if let image = still() { return .init(image: image, frames: nil, complete: true) }
        if let first = loop()?.frames.first { return .init(image: UIImage(cgImage: first), frames: nil, complete: true) }
        return .init(image: placeholder(), frames: nil, complete: false)
    }
}

/// A RAM cache purge alone does not free frames retained by mounted SwiftUI
/// cells. Freeze those cells to their current poster, then restore only demand
/// from still-visible views after a quiet interval.
@MainActor final class ThumbnailPressure: ObservableObject {
    static let shared = ThumbnailPressure()
    @Published private(set) var constrained = false
    private var cooldown: Task<Void, Never>?
    func received() {
        cooldown?.cancel()
        if !constrained { constrained = true }
        cooldown = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.constrained = false
        }
    }
}
