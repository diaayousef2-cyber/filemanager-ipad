import SwiftUI
import FileManagerCore

enum DeviceBudget {
    static let highMemory = ProcessInfo.processInfo.physicalMemory >= 12 * 1024 * 1_048_576
    static let thumbnailBytes = (highMemory ? 384 : 96) * 1_048_576
    static let imageBytes = (highMemory ? 160 : 64) * 1_048_576
    static let documentBytes = (highMemory ? 256 : 64) * 1_048_576
    static let thumbnailJobs = highMemory ? 4 : 2
}

/// Bounds work before loading source bytes, so offscreen tasks cannot flood RAM.
actor ThumbnailGate {
    static let shared = ThumbnailGate()
    private var available = DeviceBudget.thumbnailJobs
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []
    func acquire() async throws {
        try Task.checkCancellation()
        if available > 0 { available -= 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters.append((id, continuation)) }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    func release() {
        if !waiters.isEmpty { waiters.removeFirst().1.resume() }
        else { available += 1 }
    }
    private func cancel(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.0 == id }) { waiters.remove(at: index).1.resume(throwing: CancellationError()) }
    }
}

/// Design tokens shared by every screen.
enum Design {
    static let accent = Color.indigo
    static let canvas = Color(uiColor: .systemGroupedBackground)
    static let panel = Color(uiColor: .secondarySystemGroupedBackground)
    static let radius: CGFloat = Radius.panel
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
    /// Springs stay short; callers pass `nil` under Reduce Motion.
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.86)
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
