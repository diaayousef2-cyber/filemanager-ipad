import SwiftUI
import FileManagerCore

enum DeviceBudget {
    static let highMemory = ProcessInfo.processInfo.physicalMemory >= 12 * 1024 * 1_048_576
    static let thumbnailBytes = (highMemory ? 384 : 96) * 1_048_576
    static let imageBytes = (highMemory ? 160 : 64) * 1_048_576
    static let documentBytes = (highMemory ? 256 : 64) * 1_048_576
    static let thumbnailJobs = highMemory ? 4 : 2
}

/// Bounds work before loading source bytes, so offscreen tasks cannot flood RAM. Urgent work (a
/// cell on screen) normally goes before the rest, FIFO within each lane. Background work
/// already waiting receives a turn after at most eight foreground admissions. A ticket waiting as other work
/// can be promoted when a cell on screen starts waiting for the same result.
actor ThumbnailGate {
    static let shared = ThumbnailGate()
    private var available: Int
    init(jobs: Int = DeviceBudget.thumbnailJobs) { available = max(1, jobs) }
    var waitingCount: Int { waiters.count }
    private struct Waiter { let ticket: UUID; var urgent: Bool; let continuation: CheckedContinuation<Void, Error> }
    private var waiters: [Waiter] = []
    private var foregroundStreak = 0
    /// Promoted before they started waiting.
    private var promoted: Set<UUID> = []
    func acquire(ticket: UUID = UUID(), urgent: Bool = false) async throws {
        try Task.checkCancellation()
        let wasPromoted = promoted.remove(ticket) != nil
        let urgent = urgent || wasPromoted
        if available > 0 { available -= 1; return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters.append(Waiter(ticket: ticket, urgent: urgent, continuation: continuation)) }
            }
        } onCancel: { Task { await self.cancel(ticket) } }
    }
    func promote(_ ticket: UUID) {
        if let index = waiters.firstIndex(where: { $0.ticket == ticket }) { waiters[index].urgent = true }
        else { if promoted.count >= 512 { promoted.removeAll() }; promoted.insert(ticket) }
    }
    func release() {
        guard !waiters.isEmpty else { foregroundStreak = 0; available += 1; return }
        let background = waiters.firstIndex { !$0.urgent }
        let index = foregroundStreak >= 8 ? (background ?? 0) : waiters.firstIndex(where: \.urgent) ?? 0
        let next = waiters.remove(at: index)
        foregroundStreak = next.urgent && background != nil ? min(8, foregroundStreak + 1) : 0
        next.continuation.resume()
    }
    private func cancel(_ ticket: UUID) {
        promoted.remove(ticket)
        if let index = waiters.firstIndex(where: { $0.ticket == ticket }) { waiters.remove(at: index).continuation.resume(throwing: CancellationError()) }
    }
}

/// Design tokens shared by every screen.
enum Design {
    static let accent = Color.indigo
    static let canvas = Color(uiColor: .systemGroupedBackground)
    static let panel = Color(uiColor: .secondarySystemGroupedBackground)
    /// Spacing scale.
    enum Space {
        static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24, xxl: CGFloat = 32
    }
    /// Corner radii: small badges, controls, tiles and cells, panels and sheets.
    enum Radius {
        static let small: CGFloat = 6, control: CGFloat = 10, tile: CGFloat = 14, panel: CGFloat = 20
    }
    /// Touch target sizes.
    enum Size {
        static let touch: CGFloat = 44, primary: CGFloat = 56
    }
    /// One vocabulary of movement. Everything that moves picks by what happens, not by taste:
    /// nothing in the browser sets its own duration or curve. Under Reduce Motion all become `fade`.
    enum Motion {
        /// A control answers: pressed, selected, shown or hidden in place.
        static let quick = Animation.spring(duration: 0.26, bounce: 0.1)
        /// Things change place or size: tabs, panes, bars, panels, rows.
        static let move = Animation.spring(duration: 0.38, bounce: 0.12)
        /// Something is picked up or let go by a finger.
        static let lift = Animation.spring(duration: 0.36, bounce: 0.22)
        /// A page grows out of its card or shrinks into it.
        static let zoom = Animation.spring(duration: 0.46, bounce: 0.1)
        /// Content gives way to other content without moving.
        static let fade = Animation.easeOut(duration: 0.18)

        @MainActor static func resolved(_ animation: Animation) -> Animation { UIAccessibility.isReduceMotionEnabled ? fade : animation }
        @MainActor static func run(_ animation: Animation = move, _ changes: () -> Void) { withAnimation(resolved(animation), changes) }
        @MainActor static func run(_ animation: Animation = move, _ changes: () -> Void, then finished: @escaping () -> Void) {
            withAnimation(resolved(animation), completionCriteria: .logicallyComplete, changes, completion: finished)
        }
    }
    static func color(_ kind: FileKind) -> Color {
        switch kind {
        case .folder: return .indigo
        case .image: return .teal
        case .video: return .purple
        case .audio: return .pink
        case .pdf: return .orange
        case .text: return .blue
        case .html: return .cyan
        case .archive: return .brown
        case .document: return .slate
        }
    }
}
extension Color { static let slate = Color(red: 0.42, green: 0.48, blue: 0.58) }

/// The round check mark shown on items while selecting.
struct SelectionMark: View {
    let selected: Bool
    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .symbolRenderingMode(.palette)
            .foregroundStyle(selected ? Color.white : Color.secondary, selected ? Design.accent : Color(uiColor: .systemBackground).opacity(0.8))
            .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
            .accessibilityHidden(true)
    }
}

extension ExplorerEntry {
    /// "3.2 MB", "12 items", or the deletion countdown, for secondary lines.
    var detail: String {
        if folder {
            guard let childCount else { return "Folder" }
            return AppModel.count(childCount, "item")
        }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
    /// The line under a name: deletion countdown, size or item count.
    var secondaryLine: String {
        if let days = daysLeft { return days == 1 ? "1 day left" : "\(days) days left" }
        return detail
    }
    var accessibilityDetail: String {
        var parts = [kind.title, secondaryLine]
        if let location, !location.isEmpty { parts.append("in " + location) }
        return parts.joined(separator: ", ")
    }
    /// Days until an item in Recently Deleted is removed for good.
    var daysLeft: Int? {
        guard let deleted else { return nil }
        let remaining = deleted.addingTimeInterval(AppModel.trashRetention).timeIntervalSinceNow
        return max(0, Int((remaining / 86_400).rounded(.up)))
    }
}

// MARK: Motion

private struct MotionModifier<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View { content.animation(reduceMotion ? Design.Motion.fade : animation, value: value) }
}

/// Slides in from an edge and fades. SwiftUI replaces it with a plain fade under Reduce Motion
/// (`hasMotion`, on by default).
private struct Arrival: Transition {
    var offset = CGSize.zero
    var scale: CGFloat = 1
    var anchor = UnitPoint.center
    func body(content: Content, phase: TransitionPhase) -> some View {
        let away = !phase.isIdentity
        content.scaleEffect(away ? scale : 1, anchor: anchor).offset(away ? offset : .zero).opacity(phase.isIdentity ? 1 : 0)
    }
}

extension View {
    /// Animates changes of `value` with one of the shared motions.
    func motion<Value: Equatable>(_ animation: Animation = Design.Motion.move, value: Value) -> some View {
        modifier(MotionModifier(animation: animation, value: value))
    }
    /// How something appears and disappears: a small distance, a small scale, and a fade.
    func arrives(x: CGFloat = 0, y: CGFloat = 0, scale: CGFloat = 1, anchor: UnitPoint = .center) -> some View {
        transition(Arrival(offset: CGSize(width: x, height: y), scale: scale, anchor: anchor))
    }
    /// Places something at a point of a space, growing out of `source` there. (An offset would not do:
    /// it moves what is drawn, not the frame a transition scales around.)
    func grows(at place: CGPoint, from source: CGPoint, in space: CGSize, scale: CGFloat = 0.8) -> some View {
        padding(.leading, max(0, place.x)).padding(.top, max(0, place.y))
            .frame(width: space.width, height: space.height, alignment: .topLeading)
            .arrives(scale: scale, anchor: UnitPoint(x: source.x / max(1, space.width), y: source.y / max(1, space.height)))
    }
}

/// Every tappable thing in the browser gives under the finger and springs back.
struct PressStyle: ButtonStyle {
    var scale: CGFloat = 0.9
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.32)
            .animation(configuration.isPressed ? .easeOut(duration: 0.08) : Design.Motion.quick, value: configuration.isPressed)
            .motion(Design.Motion.quick, value: enabled)
    }
}

extension ButtonStyle where Self == PressStyle {
    /// Icons and small controls.
    static var press: PressStyle { PressStyle() }
    /// Cards, tiles and rows: wide things move less.
    static var pressCard: PressStyle { PressStyle(scale: 0.97) }
}
