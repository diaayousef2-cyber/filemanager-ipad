#if DEBUG
import AVFoundation
import CoreVideo
import UIKit
import FileManagerCore

/// Compiled out of the delivered Release app; supplies real media for simulator tests.
enum WorkspaceDebugFixture {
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
        let entry = ExplorerEntry(id: path, name: "Clip 1.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: path)
        model.browser.navigate("http://127.0.0.1:8765/webpage.html")
        // Paused, so the player's bars stay for the tests.
        var state = PreviewWorkspace.fresh; state.wasPlaying = false
        model.stage.open(try await model.open(entry), queue: (1...3).map { ExplorerEntry(id: folder + "Clip \($0).mp4", name: "Clip \($0).mp4", kind: .video, size: 0, modified: .distantPast, publicPath: folder + "Clip \($0).mp4") }, state: state)
    }
    /// The test server supplies small, pre-encoded H.264 fixtures. The album tests
    /// exercise playback rather than encoding; a cold simulator need not wake its
    /// video encoder or create thousands of frames before the UI can start.
    static func copyPreparedVideo(_ url: URL, tint: Int = 1) async throws {
        guard (1...3).contains(tint),
              let source = URL(string: "http://127.0.0.1:8765/WorkspaceMedia/clip-\(tint).mp4") else { throw FMError.invalidData }
        var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("video/mp4", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count > 1024, data.count < 128 * 1024,
              data.dropFirst(4).prefix(4) == Data("ftyp".utf8) else {
            throw FMError.unsupported("The prepared test video is unavailable.")
        }
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
    }

    static func makeVideo(_ url: URL, tint: Int = 1, frames: Int = 48, loopFrames: Range<Int>? = nil) async throws {
        guard (1...3600).contains(frames), (0...10).contains(tint) else { throw FMError.invalidData }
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
                let pixel: UInt32
                if let loopFrames {
                    // Blue before A, green inside the loop, red from B onwards.
                    // The green ramp also identifies each frame in a screen recording.
                    if loopFrames.contains(frame) {
                        let green = 72 + 168 * (frame - loopFrames.lowerBound) / loopFrames.count
                        pixel = 0xFF100010 | (UInt32(green) << 8)
                    } else if frame < loopFrames.lowerBound {
                        pixel = 0xFF101000 | UInt32(min(240, 80 + frame * 24))
                    } else {
                        pixel = 0xFF001010 | (UInt32(min(240, 80 + (frame - loopFrames.upperBound) * 24)) << 16)
                    }
                } else {
                    pixel = UInt32(30 + (tint * 40) % 180) | (UInt32(90) << 8) | (UInt32(80 + (frame * 3) % 170) << 16) | 0xFF000000
                }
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
