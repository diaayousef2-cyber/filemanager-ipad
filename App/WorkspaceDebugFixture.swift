#if DEBUG
import AVFoundation
import CoreVideo
import UIKit
import FileManagerCore

/// Compiled out of the delivered Release app; supplies real media for simulator tests.
enum WorkspaceDebugFixture {
    static let feedbackAlbumName = "Feedback witness"

    @MainActor static func prepare(_ model: AppModel) async throws {
        try await model.publicStore.createFolder("Workspace fixtures", in: "Projects")
        let folder = "Projects/Workspace fixtures/"
        for index in 1...3 {
            let path = folder + "Clip \(index).mp4"
            try await copyPreparedVideo(try model.publicStore.fileURL(path), tint: index)
        }
        for index in 1...2 {
            let url = try model.publicStore.fileURL(folder + "Photo \(index).png")
            let data = UIGraphicsImageRenderer(size: CGSize(width: index == 1 ? 240 : 140, height: index == 1 ? 140 : 240)).pngData { context in
                (index == 1 ? UIColor.systemTeal : UIColor.systemOrange).setFill(); context.fill(CGRect(x: 0, y: 0, width: 240, height: 240))
                let title = "Reference \(index)" as NSString
                title.draw(at: CGPoint(x: 16, y: 50), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 20), .foregroundColor: UIColor.white])
            }
            try data.write(to: url)
        }
        let path = folder + "Clip 1.mp4"
        var entry = ExplorerEntry(id: path, name: "Clip 1.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: path)
        if ProcessInfo.processInfo.arguments.contains("--viewer-ui-fixture") {
            let note = String(repeating: "A continuous description with a gap between each pass. ", count: 5)
            let doc = folder + "Viewer note.txt"
            try Data("Original document contents.".utf8).write(to: model.publicStore.fileURL(doc))
            try await model.publicStore.updateAnnotation(doc, patch: .note(note))
            try await model.publicStore.updateAnnotation(path, patch: .note(note))
            entry.annotation = ItemAnnotation(note: note)
        }
        if ProcessInfo.processInfo.arguments.contains("--feedback-ui-fixture") {
            // Only reduce the separate overlap test's setup, never supply an
            // already-added item or fabricated confirmation. The real menu
            // must add the movie to this initially empty album itself.
            guard let id = model.createAlbum(feedbackAlbumName, parent: nil),
                  model.playlists.contains(where: { $0.id == id && $0.name == feedbackAlbumName && $0.entries.isEmpty }) else {
                throw FMError.unsupported("The empty feedback test album could not be prepared.")
            }
        }
        model.browser.navigate("http://127.0.0.1:8765/webpage.html")
        // Paused, so the player's bars stay for the tests.
        var state = PreviewWorkspace.fresh; state.wasPlaying = false
        model.stage.open(try await model.open(entry), queue: (1...3).map { ExplorerEntry(id: folder + "Clip \($0).mp4", name: "Clip \($0).mp4", kind: .video, size: 0, modified: .distantPast, publicPath: folder + "Clip \($0).mp4") }, state: state)
    }
    /// Built into simulator Debug only: no cold encoder, socket, or network
    /// is required before the playback test can exercise the actual app.
    static func copyPreparedVideo(_ url: URL, tint: Int = 1) async throws {
        guard (1...3).contains(tint),
              let source = Bundle.main.url(forResource: "clip-\(tint)", withExtension: "mp4", subdirectory: "WorkspaceMedia") else {
            throw FMError.unsupported("The prepared simulator video is missing.")
        }
        try Task.checkCancellation()
        try FileManager.default.copyItem(at: source, to: url)
    }

    static func copyLoopVideo(_ url: URL, name: String) throws {
        guard let source = Bundle.main.url(forResource: "clip-loop-" + name, withExtension: "mp4", subdirectory: "WorkspaceMedia") else {
            throw FMError.unsupported("Missing prepared loop fixture.")
        }
        try FileManager.default.copyItem(at: source, to: url)
    }

    static func makeVideo(_ url: URL, frames: Int = 48) async throws {
        guard (1...3600).contains(frames) else { throw FMError.invalidData }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        defer { if writer.status != .completed { writer.cancelWriting() } }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 96, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 96, kCVPixelBufferHeightKey as String: 64, kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
        guard writer.canAdd(input) else { throw FMError.unsupported("The simulator cannot create the fixture video input.") }
        writer.add(input); guard writer.startWriting() else { throw writer.error ?? FMError.invalidData }; writer.startSession(atSourceTime: .zero)
        let startupDeadline = Date().addingTimeInterval(45)
        for frame in 0..<frames {
            // The writer can accept three queued frames before a cold simulator
            // finishes opening its encoder. Give that first batch one deadline.
            let deadline = frame < 4 ? startupDeadline : Date().addingTimeInterval(10)
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard Date() < deadline, writer.status == .writing else { throw writer.error ?? FMError.unsupported("Fixture encoder stalled before frame \(frame); writer status \(writer.status.rawValue).") }
                try await Task.sleep(for: .milliseconds(2))
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 96, 64, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { throw FMError.invalidData }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let address = CVPixelBufferGetBaseAddress(buffer) {
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                let pixel = UInt32(70) | (UInt32(90) << 8) | (UInt32(80 + (frame * 3) % 170) << 16) | 0xFF000000
                address.assumingMemoryBound(to: UInt32.self).update(repeating: pixel, count: stride * 64 / 4)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 12)) else { throw writer.error ?? FMError.invalidData }
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? FMError.invalidData }
    }
}
#endif
