import SwiftUI
import FileManagerCore

/// The capsule above the content while jobs run: the newest job, its progress, Cancel, and how
/// many others run. Tapping it opens the operations sheet.
struct OperationCapsule: View {
    @ObservedObject var center: OperationCenter
    var body: some View {
        let active = center.active
        if let job = active.first {
            JobCapsule(job: job, others: active.count - 1) { center.shown = true }
                .id(job.id)
        }
    }
}

private struct JobCapsule: View {
    @ObservedObject var job: FileJob
    let others: Int
    let open: () -> Void
    /// Quick jobs finish before the capsule appears, so it never flickers.
    @State private var visible = false
    var body: some View {
        HStack(spacing: 14) {
            Button(action: open) {
                HStack(spacing: 14) {
                    if let fraction = job.fraction {
                        ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.small)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(job.state == .waiting ? job.title + " (waiting)" : job.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(minWidth: 150, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows all operations.")
            .accessibilityIdentifier("operations.open")
            if job.crossingID != nil, job.state == .running {
                Button("Pause", systemImage: "pause.fill", action: job.pause).labelStyle(.iconOnly).buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("progress.pause")
            }
            Button("Cancel", action: job.cancel).buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("progress.cancel")
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            visible = true
        }
        .accessibilityElement(children: .contain)
    }
    private var detail: String {
        var parts: [String] = []
        if job.bytesTotal > 0 { parts.append(TransferText.bytes(job)) }
        else if job.total > 1 { parts.append("\(job.completed) of \(job.total)") }
        if let current = job.current { parts.append(current) }
        if !job.failures.isEmpty { parts.append(AppModel.count(job.failures.count, "problem")) }
        if others > 0 { parts.append("+\(others) more") }
        return parts.isEmpty ? "Working…" : parts.joined(separator: " · ")
    }
}

/// Every operation of this session: running ones with progress and Cancel, finished ones with
/// what happened, failed items and Retry. Memory only; private jobs leave the list at lock.
struct OperationCenterView: View {
    @ObservedObject var center: OperationCenter
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                let active = center.active
                let finished = center.jobs.filter { !$0.active && $0.state != .paused }
                if center.jobs.isEmpty {
                    ContentUnavailableView("No operations", systemImage: "checkmark.circle", description: Text("Copies, imports and other file operations appear here while they run."))
                }
                if !active.isEmpty {
                    Section("Running") { ForEach(active) { JobRow(job: $0) } }
                }
                let paused = center.paused
                if !paused.isEmpty {
                    Section {
                        ForEach(paused) { JobRow(job: $0) }
                    } header: { Text("Paused") } footer: {
                        Text("Paused transfers continue where they stopped, also after the app was closed. Cancel keeps the items that already arrived.")
                    }
                }
                if !finished.isEmpty {
                    Section {
                        ForEach(finished) { JobRow(job: $0) }
                    } header: { Text("Finished") } footer: {
                        Text("Operations keep running when you switch apps for the short time iPadOS allows. Keep File Manager open for long copies.")
                    }
                }
            }
            .appNavigationTitle("Operations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear") { center.clear() }.disabled(!center.jobs.contains { !$0.active && $0.state != .paused })
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct JobRow: View {
    @ObservedObject var job: FileJob
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            HStack(spacing: Design.Space.m) {
                Image(systemName: icon).font(.title3).symbolRenderingMode(.hierarchical).foregroundStyle(tint).frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title).font(.body.weight(.medium)).lineLimit(2)
                    Text(status).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: Design.Space.s)
                if job.state == .paused {
                    Button("Resume", systemImage: "play.fill") { job.resumeAction?() }.buttonStyle(.borderedProminent).controlSize(.small).accessibilityIdentifier("job.resume")
                    Button("Cancel", role: .destructive, action: job.cancel).buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("job.discard")
                } else if job.active {
                    if job.crossingID != nil, job.state == .running {
                        Button("Pause", systemImage: "pause.fill", action: job.pause).buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("job.pause")
                    }
                    Button("Cancel", role: .cancel, action: job.cancel).buttonStyle(.bordered).controlSize(.small)
                } else if !job.failures.isEmpty, let retry = job.retry {
                    Button("Retry Failed", action: retry).buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("job.retry")
                }
            }
            if job.active || job.state == .paused, let fraction = job.fraction { ProgressView(value: fraction).tint(job.state == .paused ? .secondary : Design.accent) }
            if job.crossingID != nil, job.active || job.state == .paused { TransferDetails(job: job) }
            if !job.failures.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    ForEach(Array(job.failures.prefix(200).enumerated()), id: \.offset) { _, failure in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(failure.name).font(.subheadline).lineLimit(1)
                            Text(failure.message).font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if job.failures.count > 200 { Text("and \(job.failures.count - 200) more").font(.caption).foregroundStyle(.secondary) }
                } label: {
                    Text(AppModel.count(job.failures.count, "item") + " could not be completed").font(.subheadline).foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 4)
    }
    private var icon: String {
        switch job.state {
        case .waiting: return "clock"
        case .running: return job.symbol
        case .paused: return "pause.circle.fill"
        case .finished: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        }
    }
    private var tint: Color {
        switch job.state {
        case .finished: return .green
        case .failed: return .orange
        case .cancelled: return .secondary
        default: return Design.accent
        }
    }
    private var status: String {
        switch job.state {
        case .waiting: return "Waiting for another operation in this library"
        case .paused: return job.total > 0 ? "\(job.completed) of \(job.total) files" : "Paused"
        case .running:
            var parts: [String] = []
            if job.bytesTotal > 0 { parts.append("\(job.completed) of \(job.total) files") }
            else if job.total > 1 { parts.append("\(job.completed) of \(job.total)") }
            if let current = job.current { parts.append(current) }
            return parts.isEmpty ? "Working…" : parts.joined(separator: " · ")
        case .finished, .failed, .cancelled:
            let time = job.started.formatted(date: .omitted, time: .shortened)
            if let outcome = job.outcome { return outcome + " · " + time }
            switch job.state {
            case .cancelled: return "Cancelled · " + time
            case .failed: return "Did not finish · " + time
            default: return "Done · " + time
            }
        }
    }
}

/// Bytes, speed, time left and the current file of a transfer; "Stalled" when nothing moved for a while.
private struct TransferDetails: View {
    @ObservedObject var job: FileJob
    @State private var stalledSample: Date?
    var body: some View {
        let moving = job.state == .running && job.bytesTotal > job.bytesDone
        let stalled = moving && (stalledSample == job.lastMoved || job.stalled(at: .now))
        let observing = moving && stalledSample != job.lastMoved
        return details(stalled: stalled)
            .task(id: observing) {
                guard observing else { return }
                // Progress itself redraws this row. An alarm is only necessary to
                // announce the transition from running to stalled. Frequent byte
                // reports leave this one sleeping task alone; no per-second clock
                // continues firing after a transfer is stuck, queued or paused.
                while !Task.isCancelled, job.state == .running, job.bytesTotal > job.bytesDone {
                    let now = Date()
                    if job.stalled(at: now) { stalledSample = job.lastMoved; return }
                    let due = job.lastMoved.addingTimeInterval(FileJob.stallInterval)
                    let delay = max(0.01, min(FileJob.stallInterval, due.timeIntervalSince(now)))
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                }
            }
    }
    private func details(stalled: Bool) -> some View {
        return VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Design.Space.s) {
                    Text(TransferText.bytes(job))
                    if job.state == .running, job.speed > 0, !stalled { Text("· " + TransferText.speed(job.speed)) }
                    if job.state == .running, !stalled, let left = job.remaining { Text("· " + TransferText.duration(left) + " left") }
                    if stalled {
                        Label("Stalled", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityLabel("Stalled: no progress for at least " + TransferText.duration(FileJob.stallInterval))
                    }
                }
                if let current = job.current, job.state == .running { Text(current).lineLimit(1).truncationMode(.middle) }
            }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }
}

@MainActor enum TransferText {
    static func bytes(_ job: FileJob) -> String {
        ByteCountFormatter.string(fromByteCount: job.bytesDone, countStyle: .file) + " of " + ByteCountFormatter.string(fromByteCount: job.bytesTotal, countStyle: .file)
    }
    static func speed(_ value: Double) -> String {
        guard value.isFinite, value >= 0, let count = Int64(exactly: value.rounded(.down)) else { return "—" }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: .file) + "/s"
    }
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, let total = Int(exactly: seconds.rounded(.up)) else { return "—" }
        if total < 60 { return "\(max(1, total)) s" }
        if total < 3600 { return "\(total / 60) min" }
        return "\(total / 3600) h \((total % 3600) / 60) min"
    }
}
