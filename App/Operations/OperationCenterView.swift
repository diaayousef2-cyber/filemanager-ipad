import SwiftUI
import FileManagerCore

/// The capsule above the content while jobs run: the newest job, its progress, Cancel, and how
/// many others run. Tapping it opens the operations sheet.
struct OperationCapsule: View {
    @ObservedObject var center: OperationCenter
    let open: () -> Void
    @Environment(\.privateRealm) private var privately
    var body: some View {
        // Jobs of the private library show only in its own windows: their titles name files.
        let shown = center.jobs.filter { (privately || !$0.privateLibrary) && ($0.active || $0.state == .paused && $0.pausedHere) }
        if let job = shown.first(where: \.active) ?? shown.first {
            JobCapsule(job: job, others: shown.count - 1, open: open)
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
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let expanded = typeSize.isAccessibilitySize
        HStack(spacing: Design.Space.xs) {
            Button(action: open) {
                HStack(spacing: Design.Space.m) {
                    ProgressRing(value: job.state == .waiting ? 0 : job.fraction, tone: job.state == .running ? .running : .paused, size: 38, symbol: job.symbol)
                    VStack(alignment: .leading, spacing: Design.Space.xxs) {
                        Text(job.title).font(.subheadline.weight(.semibold)).lineLimit(expanded ? 2 : 1).multilineTextAlignment(.leading)
                        SteadyText(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(minWidth: 0, alignment: .leading)
                }
                .padding(.leading, Design.Space.m).padding(.vertical, Design.Space.s)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressCard)
            .accessibilityHint("Shows all operations.")
            .accessibilityIdentifier("operations.open")
            HStack(spacing: Design.Space.xs) {
                if job.transfers, job.state == .running {
                    IconButton("Pause", symbol: "pause.fill", action: job.pause).accessibilityIdentifier("progress.pause")
                } else if job.state == .paused {
                    IconButton("Resume", symbol: "play.fill") { job.resumeAction?() }.disabled(job.discardingCrossing).accessibilityIdentifier("progress.resume")
                }
                IconButton("Cancel", symbol: "xmark", action: job.cancel).accessibilityIdentifier("progress.cancel")
            }
        }
        .padding(.trailing, expanded ? Design.Space.m : Design.Space.xs)
        // Beyond this the capsule would cover the page it lies on.
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .shimmer(job.state == .running, radius: 30)
        .floatingGlass(in: expanded ? AnyShape(.rounded(Design.Radius.panel)) : AnyShape(Capsule()))
        .frame(maxWidth: expanded ? 640 : nil)
        .padding(.horizontal, Design.Space.l)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            Design.Motion.run(Design.Motion.fade) { visible = true }
        }
        .accessibilityElement(children: .contain)
        .accessibilityHidden(!visible)
    }
    private var detail: String {
        var parts: [String] = []
        if job.state == .waiting { parts.append("Waiting") }
        else if job.state == .paused { parts.append("Paused") }
        if job.state == .waiting {}
        else if job.bytesTotal > 0 { parts.append(Format.bytes(job.bytesDone) + " of " + Format.bytes(job.bytesTotal)) }
        else if job.total > 1 { parts.append("\(job.completed.formatted()) of \(job.total.formatted())") }
        if let current = job.current { parts.append(current) }
        if !job.failures.isEmpty { parts.append(Format.count(job.failures.count, "problem")) }
        if others > 0 { parts.append("+\(others) more") }
        return parts.isEmpty ? "Working…" : parts.joined(separator: " · ")
    }
}

/// Every operation of this session: running ones with progress and Cancel, finished ones with
/// what happened, failed items and Retry. Memory only; private jobs leave the list at lock.
struct OperationCenterView: View {
    @ObservedObject var center: OperationCenter
    @Environment(\.privateRealm) private var privately
    var body: some View {
        let jobs = center.jobs.filter { privately || !$0.privateLibrary }
        let active = jobs.filter(\.active), paused = jobs.filter { $0.state == .paused }, finished = jobs.filter { !$0.active && $0.state != .paused }
        PanelSheet("Operations", size: .small, close: .done) {
            CardList {
                if !active.isEmpty { Section("Running") { ForEach(active) { JobRow(job: $0) } } }
                if !paused.isEmpty {
                    Section {
                        ForEach(paused) { JobRow(job: $0) }
                    } header: { Text("Paused") } footer: {
                        Text("Cancel keeps the items that already arrived.")
                    }
                }
                if !finished.isEmpty {
                    Section {
                        ForEach(finished) { JobRow(job: $0) }
                    } header: { Text("Finished") } footer: {
                        Text("While the app is on screen, operations always go on. After you switch to another app, iPadOS decides for how long.")
                    }
                }
            }
            .motion(value: jobs.map(\.id))
            .overlay { if jobs.isEmpty { EmptyState("No Operations", symbol: "checkmark.circle", message: "Copies, imports and other file operations appear here while they run.") } }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Clear") { Design.Motion.run { center.clearFinished(privately: privately) } }.disabled(finished.isEmpty) }
            }
        }
    }
}

private struct JobRow: View {
    @ObservedObject var job: FileJob
    @State private var expanded = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            // A narrow split window or larger accessibility text should never
            // push Cancel/Resume outside the row or squeeze its title into a strip.
            if typeSize.isAccessibilitySize {
                stackedHeading
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Design.Space.m) {
                        heading
                        Spacer(minLength: Design.Space.s)
                        HStack(spacing: Design.Space.s) { buttons }.fixedSize(horizontal: true, vertical: false)
                    }
                    stackedHeading
                }
            }
            if job.state == .running { Route(symbol: job.symbol, tint: tint).transition(.opacity) }
            if job.active || job.state == .paused, let fraction = job.fraction { ProgressLine(value: fraction, tone: job.state == .paused ? .paused : .running) }
            if job.transfers, job.bytesTotal > 0, job.active || job.state == .paused { TransferDetails(job: job) }
            if let hint = job.pausedRecoveryHint { Text(hint).font(.caption).foregroundStyle(.secondary) }
            if !job.failures.isEmpty { failures }
        }
        .padding(.vertical, Design.Space.xs)
    }
    private var heading: some View {
        HStack(spacing: Design.Space.m) {
            SymbolTile(symbol: icon, tint: tint, scale: 1.2).shimmer(job.state == .running, radius: 11).motion(value: icon)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(job.title).font(Design.Typography.row.weight(.semibold)).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                Text(status).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            }
            .accessibilityElement(children: .combine)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private var stackedHeading: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            heading
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Design.Space.s) { buttons }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .trailing, spacing: Design.Space.s) { buttons }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
    /// Files on their way.
    private struct Route: View {
        let symbol: String
        let tint: Color
        var body: some View {
            HStack(spacing: Design.Space.s) {
                Image(systemName: "folder.fill")
                FlowDots(tint: tint, count: 6)
                Image(systemName: symbol.contains("trash") ? "trash.fill" : symbol.contains("archive") || symbol.contains("zip") ? "archivebox.fill" : "folder.fill")
            }
            .font(.footnote).foregroundStyle(tint.opacity(0.8)).accessibilityHidden(true)
        }
    }
    @ViewBuilder private var buttons: some View {
        if job.state == .paused {
            Button("Resume", systemImage: "play.fill") { job.resumeAction?() }.rowAction(prominent: true).accessibilityIdentifier("job.resume")
                .disabled(job.discardingCrossing)
            Button("Cancel", role: .destructive, action: job.cancel).rowAction().accessibilityIdentifier("job.discard")
                .disabled(job.discardingCrossing)
        } else if job.active {
            if job.transfers, job.state == .running {
                Button("Pause", systemImage: "pause.fill", action: job.pause).rowAction().accessibilityIdentifier("job.pause")
            }
            Button("Cancel", action: job.cancel).rowAction()
        } else if !job.failures.isEmpty, let retry = job.retry {
            Button("Retry Failed", action: retry).rowAction().accessibilityIdentifier("job.retry")
        }
    }
    private var failures: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(Array(job.failures.prefix(200).enumerated()), id: \.offset) { _, failure in
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(failure.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                    Text(failure.message).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if job.failures.count > 200 { Text("and \((job.failures.count - 200).formatted()) more").font(.caption).foregroundStyle(.secondary) }
        } label: {
            Text(Format.count(job.failures.count, "item") + " could not be completed").font(.subheadline).foregroundStyle(Design.warning)
        }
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
        case .finished: return Design.success
        case .failed: return Design.warning
        case .cancelled: return .secondary
        default: return Design.accent
        }
    }
    private var status: String {
        switch job.state {
        case .waiting: return "Waiting for another operation in this library"
        case .paused: return job.discardingCrossing ? "Cancelling…" : job.crossingID != nil && job.total > 0 ? "\(job.completed) of \(job.total) files" : "Paused"
        case .running:
            var parts: [String] = []
            if job.crossingID != nil { parts.append("\(job.completed) of \(job.total) files") }
            else if job.bytesTotal > 0 { parts.append(Format.bytes(job.bytesDone) + " of " + Format.bytes(job.bytesTotal)) }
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
        let running = job.state == .running && !stalled
        return VStack(alignment: .leading, spacing: Design.Space.xxs) {
            HStack(spacing: Design.Space.s) {
                TransferReadout(done: job.bytesDone, total: job.bytesTotal, speed: running ? job.speed : nil, remaining: running ? job.remaining : nil)
                if stalled {
                    Label("Stalled", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Design.warning)
                        .accessibilityLabel("Stalled: no progress for at least " + Format.interval(FileJob.stallInterval))
                }
            }
            if let current = job.current, job.state == .running { Text(current).lineLimit(1).truncationMode(.middle) }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }
}
