import SwiftUI
import FileManagerCore

private enum LibraryPlace: String, CaseIterable, Identifiable {
    case trash, settings
    var id: String { rawValue }
    var title: String { self == .trash ? "Recently Deleted" : "Settings" }
    var symbol: String { self == .trash ? "trash" : "gearshape" }
}

/// Recently Deleted and Settings: small, beside the big title of the top level. Items dropped on Recently Deleted go there.
struct LibraryPlaces: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        HStack(spacing: Design.Space.s) {
            ForEach(LibraryPlace.allCases) { place in PlaceButton(place: place, count: place == .trash ? model.trashCount ?? 0 : 0) }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

private struct PlaceButton: View {
    @EnvironmentObject private var model: AppModel
    let place: LibraryPlace
    let count: Int
    @State private var targeted = false
    var body: some View {
        let tint = targeted ? Design.danger : Design.Topic.calm.color
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: targeted ? place.symbol + ".fill" : place.symbol).font(.body.weight(.semibold)).contentTransition(.symbolEffect(.replace))
                if place == .trash, count > 0 { RollingText(count).font(.footnote.weight(.bold)) }
            }
            .foregroundStyle(tint.mix(with: .primary, by: 0.35))
            .padding(.horizontal, Design.Space.m).frame(minWidth: Design.Size.touch, minHeight: Design.Size.touch)
            .background(tint.opacity(targeted ? 0.3 : 0.14), in: Capsule())
            .overlay { Capsule().strokeBorder(targeted ? tint : Design.border, lineWidth: targeted ? 2 : 0.75) }
            .contentShape(Capsule())
        }
        .buttonStyle(.press).hovers(.lift, radius: Design.Size.touch / 2)
        .contextMenu {
            Button("Open", systemImage: place.symbol, action: open)
            if place == .trash {
                Button("Empty Recently Deleted", systemImage: "trash.slash", role: .destructive) { model.confirmation = .emptyTrash }.disabled(count == 0)
            }
        }
        .takesRows(place == .trash ? .trash : nil, targeted: $targeted)
        .scaleEffect(targeted ? 1.15 : 1).motion(Design.Motion.lift, value: targeted).motion(Design.Motion.quick, value: count)
        .help(place.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(place.title)
        .accessibilityValue(place == .trash ? (count == 0 ? "Empty" : Format.count(count, "item")) : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(place == .trash ? "Opens Recently Deleted. Drop items here to delete them." : "Opens Settings.")
        .accessibilityIdentifier("place." + place.rawValue)
        .accessibilityShowsLargeContentViewer { Label(place.title, systemImage: place.symbol) }
    }
    private func open() { if place == .trash { model.show(.trash) } else { model.openSettings() } }
}

/// Below the folders of the top level: the space the open library takes, as a living piece of the page.
struct LibraryRootFooter: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dynamicTypeSize) private var type
    private let look = StorageLook.shared
    var body: some View {
        let summary = look.summary(of: model)
        Button { model.openSettings(.storage) } label: {
            Group {
                if type.isAccessibilitySize { VStack(alignment: .leading, spacing: Design.Space.m) { gauge; facts(summary) } }
                else { HStack(spacing: Design.Space.xl) { gauge; facts(summary) } }
            }
            .padding(Design.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(tint: Design.accent)
        }
        .buttonStyle(.pressCard).hovers(.lift, radius: Design.Radius.card)
        .padding(.horizontal, model.display.layout == .grid ? TileMetrics.inset : Design.Space.l + 4)
        .padding(.top, Design.Space.xs).padding(.bottom, Design.Space.xl)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Storage")
        .accessibilityValue(summary.map { Format.bytes($0.bytes) + " in " + Format.count($0.count, "file") + ". " + Format.bytes(look.free) + " free on this iPad." } ?? "Counting")
        .accessibilityAddTraits(.isButton).accessibilityHint("Shows what takes the space.")
        .accessibilityIdentifier("place.storage")
        .task(id: StorageLook.Request(session: model.presentationID, library: model.inVault, listing: model.listing.revision)) { await look.read(model) }
    }
    private var gauge: some View {
        LiquidGauge(level: look.used, tint: look.used > 0.92 ? Design.warning : Design.accent) {
            VStack(spacing: 0) {
                Text(look.used, format: .percent.precision(.fractionLength(0))).font(.headline.monospacedDigit()).contentTransition(.numericText(value: look.used))
                Text("full").font(.caption2.weight(.medium)).opacity(0.85)
            }
            .foregroundStyle(look.used > 0.5 ? Color.white : Color.primary)
            .shadow(color: .black.opacity(look.used > 0.5 ? 0.35 : 0), radius: 2)
        }
        .frame(width: 84, height: 84)
    }
    private func facts(_ summary: StorageSummary?) -> some View {
        VStack(alignment: .leading, spacing: Design.Space.m) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Design.Space.s) { amount(summary); Spacer(minLength: 0); left }
                VStack(alignment: .leading, spacing: Design.Space.xs) { amount(summary); left }
            }
            ShareBar(shares: summary.map(Self.shares) ?? [], counting: summary == nil)
            if let summary, !summary.shares.isEmpty {
                FlowLayout(spacing: Design.Space.l) {
                    ForEach(summary.shares) { share in
                        HStack(spacing: 6) {
                            Image(systemName: share.group.kind.symbol).foregroundStyle(Design.color(share.group.kind))
                            Text(share.group.rawValue).foregroundStyle(Color.primary)
                            Text(Format.bytes(share.bytes)).foregroundStyle(Color.secondary).monospacedDigit()
                        }
                        .font(.footnote.weight(.medium))
                    }
                }
            }
        }
    }
    private func amount(_ summary: StorageSummary?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Design.Space.s) {
            RollingText(summary.map { Format.bytes($0.bytes) } ?? "Counting…", value: Double(summary?.bytes ?? 0)).font(Design.Typography.figure).lineLimit(1)
            Text("in " + model.rootName).font(.subheadline).foregroundStyle(Color.secondary).lineLimit(1)
        }
    }
    @ViewBuilder private var left: some View {
        if look.capacity > 0 { FactChip(Format.bytes(look.free) + " free", symbol: "internaldrive", tint: look.used > 0.92 ? Design.warning : Design.success, value: Double(look.free)) }
    }
    static func shares(_ summary: StorageSummary) -> [ShareBar.Share] {
        summary.shares.map { ShareBar.Share(id: $0.group.rawValue, amount: Double($0.bytes), tint: Design.color($0.group.kind)) }
    }
}

/// The space the open library takes and how full the iPad is, counted when the top level is shown: never more often
/// than every few minutes, away from the main actor, and only in memory. Another library or a lock forgets it.
@MainActor @Observable final class StorageLook {
    static let shared = StorageLook()
    struct Request: Equatable { let session: UUID, library: Bool, listing: Int }
    private struct Counted { let session: UUID?, summary: StorageSummary, at: TimeInterval }
    /// One count for each library, whichever windows show it.
    private var counted: [Bool: Counted] = [:]
    private(set) var capacity: Int64 = 0
    private(set) var free: Int64 = 0
    var used: Double { Self.used(free: free, of: capacity) }
    static func used(free: Int64?, of capacity: Int64) -> Double { capacity > 0 ? min(1, max(0, 1 - Double(free ?? capacity) / Double(capacity))) : 0 }

    func summary(of model: AppModel) -> StorageSummary? {
        guard let counted = counted[model.inVault], counted.session == model.privateAlbumSession || !model.inVault, !model.obscured else { return nil }
        return counted.summary
    }
    func forget() { counted = [:] }

    func read(_ model: AppModel) async {
        let session = model.presentationID, library = model.inVault, known = summary(of: model) != nil
        let now = ProcessInfo.processInfo.systemUptime
        // Small libraries are counted in no time; a large one keeps its numbers for a while.
        guard !known || now - (counted[library]?.at ?? 0) > ((counted[library]?.summary.count ?? 0) > 5_000 ? 300 : 3) else { return }
        // After the page has arrived.
        do { try await Task.sleep(for: .milliseconds(known ? 1_500 : 450)) } catch { return }
        let space = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        let vault = model.vault, store = model.publicStore
        let next: StorageSummary?
        if library { next = try? await Self.count(vault) } else { next = try? await Self.count(store) }
        guard let next, !Task.isCancelled, session == model.presentationID, library == model.inVault else { return }
        if let total = space?.volumeTotalCapacity { capacity = Int64(total) }
        if let left = space?.volumeAvailableCapacityForImportantUsage, left > 0 { free = left }
        counted[library] = Counted(session: library ? model.privateAlbumSession : nil, summary: next, at: now)
    }
    private nonisolated static func count(_ vault: VaultStore) async throws -> StorageSummary {
        let files = try await vault.allFiles()
        return try await BackgroundWork.run(priority: .utility) { try StorageSummary(files.lazy.map { AppModel.entry($0) }) { try Task.checkCancellation() } }
    }
    private nonisolated static func count(_ store: PublicStore) async throws -> StorageSummary {
        let files = try await store.allFiles()
        return try await BackgroundWork.run(priority: .utility) { try StorageSummary(files.lazy.map { AppModel.entry($0) }) { try Task.checkCancellation() } }
    }
}
