import SwiftUI
import AVFoundation
import FileManagerCore

/// One export of an editor: written to a protected staging folder, looked over, then added beside the
/// original under a free name. The original is only ever read. Closing the editor does not stop it (the
/// running operations show it); a private one ends when its library locks.
@MainActor final class ExportRun: ObservableObject {
    enum State: Equatable {
        case idle
        /// How far, once known.
        case running(Double?)
        case done(String)
        case failed(String)
    }
    @Published private(set) var state = State.idle
    private var job: FileJob?
    private var id = UUID()
    var running: Bool { if case .running = state { return true }; return false }

    /// `seconds`: the length the result must have. `make` prepares the work.
    func start(_ model: AppModel, name: String, beside source: ExplorerEntry, choice: ExportChoice, seconds: Double, make: @escaping @MainActor () async throws -> MediaEncoder.Job) {
        guard !running else { return }
        let session = model.privateAlbumSession, run = UUID()
        id = run; state = .running(nil)
        job = model.startJob("Exporting “" + name + "”", symbol: "film", onError: { [weak self, weak model] error in
            let text = FileJob.message(error)
            if let self { self.finish(run, .failed(text)) } else { model?.notice = text }
        }, cleanup: { [weak self] in
            // Cancelled: neither done nor failed.
            if let self, self.id == run { self.job = nil; if self.running { self.set(.idle) } }
        }) { [weak self, weak model] job in
            guard let model else { return }
            let directory = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: directory) }
            let pending = directory.appendingPathComponent("Output." + choice.format.ext)
            let work = try await make()
            try await MediaEncoder.export(work, to: pending) { fraction in
                job.report(Int(fraction * 1000), 1000)
                Task { @MainActor in self?.progress(run, fraction) }
            }
            try await Self.check(pending, job: work, seconds: seconds)
            let size = (try? pending.freshResourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }
            try await model.saveGeneratedFile(pending, name: name, source: source, session: session)
            let text = "Saved “" + name + "”" + (size.map { " · " + Format.bytes($0) } ?? "")
            if let self { self.finish(run, .done(text)); job.outcome = text } else { model.announce(job, text, symbol: "film", undo: nil) }
        }
    }
    func cancel() { job?.cancel() }
    /// The result was read, or something changed since.
    func clear() { if !running, state != .idle { set(.idle) } }

    /// Before publishing, validate the streams actually requested. A file with the right duration
    /// but no audio track was formerly accepted as a complete, unmuted export.
    static func check(_ url: URL, job: MediaEncoder.Job, seconds: Double) async throws {
        func incomplete() -> FMError { .unsupported("The export did not come out complete, so nothing was saved. The original was not touched. Try again.") }
        try Task.checkCancellation()
        if job.format == .gif {
            // The writer already validated every image block. Check the finalized container
            // without loading the whole animation (or decoding every picture twice).
            let complete = try await BackgroundWork.run {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let size = try file.seekToEnd()
                guard size > 13 else { return false }
                try file.seek(toOffset: 0)
                let signature = try file.read(upToCount: 6)
                guard signature == Data("GIF89a".utf8) || signature == Data("GIF87a".utf8) else { return false }
                try file.seek(toOffset: size - 1)
                return try file.read(upToCount: 1) == Data([0x3B])
            }
            guard complete else { throw incomplete() }
        } else {
            let made = AVURLAsset(url: url), length = try await made.load(.duration).seconds
            guard length.isFinite, length > 0, seconds.isFinite, seconds > 0,
                  abs(length - seconds) <= max(0.5, seconds * 0.02) else { throw incomplete() }
            if job.format == .video {
                guard let video = try await made.loadTracks(withMediaType: .video).first,
                      try await video.load(.timeRange).duration > .zero else { throw incomplete() }
            }
            let wantsAudio: Bool
            if job.format == .audio { wantsAudio = true }
            else if job.silent { wantsAudio = false }
            else { wantsAudio = !(try await job.asset.loadTracks(withMediaType: .audio)).isEmpty }
            if wantsAudio {
                guard let audio = try await made.loadTracks(withMediaType: .audio).first,
                      try await audio.load(.timeRange).duration > .zero else { throw incomplete() }
            }
        }
        try Task.checkCancellation()
    }

    private func progress(_ run: UUID, _ fraction: Double) { if id == run, running { state = .running(fraction) } }
    private func finish(_ run: UUID, _ next: State) { if id == run { set(next) } }
    private func set(_ next: State) { Design.Motion.run { state = next } }
}

/// The export's button and what became of it, the same in both editors.
struct ExportControls: View {
    @ObservedObject var run: ExportRun
    let format: ExportFormat
    let enabled: Bool
    let action: () -> Void
    var body: some View {
        VStack(spacing: Design.Space.m) {
            switch run.state {
            case .running(let fraction):
                HStack(spacing: Design.Space.m) {
                    ProgressRing(value: fraction, size: 30)
                    VStack(alignment: .leading, spacing: Design.Space.xxs) {
                        RollingText(fraction.map { "Exporting · " + Format.percent($0) } ?? "Preparing…", value: fraction ?? 0).font(.subheadline.weight(.semibold))
                        Text("Goes on if you close this.").font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Cancel", role: .destructive, action: run.cancel).rowAction()
                }
                .transition(.opacity)
            default:
                Button(action: action) { Label("Save New " + format.ext.uppercased(), systemImage: "square.and.arrow.down").frame(maxWidth: .infinity) }
                    .primaryAction().disabled(!enabled).accessibilityIdentifier("export.save")
                    .transition(.opacity)
            }
            switch run.state {
            case .done(let text): Label(text, systemImage: "checkmark.circle.fill").foregroundStyle(Design.success).arrives(y: 6)
            case .failed(let text): Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Design.warning).arrives(y: 6)
            default: EmptyView()
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity)
    }
}
