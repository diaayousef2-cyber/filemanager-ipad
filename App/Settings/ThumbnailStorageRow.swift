import SwiftUI

/// Counts and clears only the previews of the library that owns this row. Rereading its size never
/// re-enumerates the library's files. Old reads (including errors) cannot overwrite a later clear or unlock.
struct ThumbnailStorageRow: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dynamicTypeSize) private var type
    let origin: FileInteractionSession
    let refresh: Int
    @State private var size: Int64?
    @State private var problem: String?
    @State private var clearing = false
    @State private var operation: Task<Void, Never>?
    @State private var generation: UInt = 0

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Design.Space.s))
                                             : AnyLayout(HStackLayout(spacing: Design.Space.m))
        layout {
            RowLabel("Thumbnail Cache", detail: problem ?? "Clearing these previews keeps your chosen frames and crops.", symbol: "photo.stack.fill")
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: Design.Space.s) {
                if let size { RollingText(Format.bytes(size), value: Double(size)).foregroundStyle(.secondary) }
                if problem != nil {
                    Button("Try Again") { start(clear: false) }.rowAction()
                } else if size == nil || clearing { ProgressRing(size: 20) }
                Button("Clear", role: .destructive) { start(clear: true) }.rowAction()
                    .disabled(clearing || (size ?? 0) == 0).accessibilityIdentifier("settings.clearThumbnailCache")
            }
        }
        .onChange(of: refresh, initial: true) { _, _ in if !clearing { start(clear: false) } }
        .onDisappear { generation &+= 1; operation?.cancel(); operation = nil; clearing = false }
    }

    private func start(clear: Bool) {
        guard origin == model.fileInteractionSession else { return }
        generation &+= 1
        let stamp = generation
        operation?.cancel(); clearing = clear; problem = nil
        operation = Task { @MainActor in
            @MainActor func current() -> Bool {
                guard !Task.isCancelled, stamp == generation else { return false }
                return model.fileInteractionSession == origin
            }
            guard current() else { return }
            do {
                if clear { try await ThumbnailLoader.shared.clearDisk(model: model, origin: origin) }
                guard current() else { return }
                let bytes = try await ThumbnailLoader.shared.diskSize(model: model, origin: origin)
                guard current() else { return }
                size = bytes
            } catch {
                guard current() else { return }
                size = nil
                problem = clear ? "Could not finish clearing the previews. Check their size and try again." : "Could not read the size of the previews."
            }
            clearing = false; operation = nil
        }
    }
}
