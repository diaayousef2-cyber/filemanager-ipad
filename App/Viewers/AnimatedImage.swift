import SwiftUI
import UIKit

struct AnimatedImage: UIViewRepresentable {
    let source: GIFFrameSource
    let poster: UIImage?
    let paused: Bool
    func makeUIView(context: Context) -> GIFSurface { GIFSurface() }
    func updateUIView(_ view: GIFSurface, context: Context) { view.set(source: source, poster: poster, paused: paused) }
    static func dismantleUIView(_ view: GIFSurface, coordinator: ()) { view.stop() }
}

/// Decode just the next frame, off-main, while the current frame is visible.
/// There is no polling or display link. Pausing retains the current picture and
/// remaining duration; hidden/shelved windows issue no next-frame requests.
final class GIFSurface: UIView {
    private let imageView = UIImageView()
    private var source: GIFFrameSource?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var observers: [NSObjectProtocol] = []
    private var paused = false
    private var active = UIApplication.shared.applicationState == .active
    private var underPressure = false
    private var shownIndex: Int?, frameCount = 0, shownSide = 0
    private var remaining = 0.0
    private var deadline: CFTimeInterval?
    private struct Key: Equatable { let side: Int; let paused: Bool }
    private var running: Key?

    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.contentMode = .scaleAspectFit; imageView.clipsToBounds = true; addSubview(imageView)
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.active = false; self?.reconcile() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.active = true; self?.underPressure = false; self?.reconcile() }
            },
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.memoryWarning() }
            }
        ]
    }
    required init?(coder: NSCoder) { nil }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) }; task?.cancel() }
    override func layoutSubviews() { super.layoutSubviews(); imageView.frame = bounds; reconcile() }
    override func didMoveToWindow() { super.didMoveToWindow(); reconcile() }
    func set(source next: GIFFrameSource, poster: UIImage?, paused: Bool) {
        if source !== next {
            suspend(); source = next; imageView.image = poster
            shownIndex = nil; shownSide = 0; frameCount = 0; remaining = 0
        } else if imageView.image == nil { imageView.image = poster }
        self.paused = paused
        reconcile()
    }
    private func suspend() {
        if let deadline { remaining = max(0, deadline - CACurrentMediaTime()) }
        deadline = nil; generation = UUID(); task?.cancel(); task = nil; running = nil
    }
    private func memoryWarning() {
        suspend(); underPressure = true
        if let source { Task { await source.discardCachedInput() } }
        reconcile()
    }
    private func reconcile() {
        guard let source, active, window != nil, !bounds.isEmpty else { if running != nil { suspend() }; return }
        let pixels = max(bounds.width, bounds.height) * max(1, traitCollection.displayScale)
        let limit = underPressure ? 768 : 3072
        let side = min(limit, [160, 320, 512, 768, 1024, 1536, 2048, 2560, 3072].first { CGFloat($0) >= pixels } ?? 3072)
        let key = Key(side: side, paused: paused)
        guard running != key else { return }
        suspend()
        running = key
        if (paused || frameCount == 1), shownIndex != nil, shownSide == side { return }
        let token = generation, index = shownIndex ?? 0, count = frameCount
        let redraw = shownIndex == nil || shownSide != side
        let wait = remaining
        task = Task { @MainActor [weak self] in
            var current = index, total = count
            var due = CACurrentMediaTime() + wait
            if redraw {
                guard let frame = await source.frame(at: current, maxSide: side),
                      !Task.isCancelled, self?.generation == token else { return }
                self?.show(frame, side: side)
                total = frame.count; due = CACurrentMediaTime() + frame.delay
            }
            guard !key.paused, total > 1 else { return }
            while !Task.isCancelled, self?.generation == token {
                let next = (current + 1) % total
                self?.deadline = due
                // ImageIO completes ahead of the presentation deadline when possible.
                // One structured child means cancellation also cancels pending pre-decode.
                async let decoded = source.frame(at: next, maxSide: side)
                let delay = due - CACurrentMediaTime()
                if delay > 0 { do { try await Task.sleep(for: .seconds(delay)) } catch { return } }
                guard let frame = await decoded, !Task.isCancelled, self?.generation == token else { return }
                self?.show(frame, side: side); current = frame.index
                let now = CACurrentMediaTime()
                due = max(due + frame.delay, now + min(0.02, frame.delay))
            }
        }
    }
    private func show(_ frame: GIFDecodedFrame, side: Int) {
        imageView.image = UIImage(cgImage: frame.image); shownIndex = frame.index
        shownSide = side; frameCount = frame.count; remaining = frame.delay; deadline = nil
    }
    func stop() { suspend(); source = nil; shownIndex = nil; frameCount = 0; shownSide = 0; imageView.image = nil }
}
