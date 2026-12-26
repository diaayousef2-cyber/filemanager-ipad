import CoreGraphics
import ImageIO
import Foundation
import FileManagerCore

/// A persistent parser can silently substitute a blank page after a short native
/// callback. Preserve the first authenticated-read error for its caller instead.
final class NativeReadStatus: @unchecked Sendable {
    let reader: CryptoReader
    private let lock = NSLock()
    private var failure: FMError?
    init(_ reader: CryptoReader) { self.reader = reader }
    fileprivate func fail(_ error: Error) { lock.withLock { if failure == nil { failure = (error as? FMError) ?? .invalidData } } }
    func check() throws {
        if let failure = lock.withLock({ self.failure }) { throw failure }
        // No disk IO and no decryption: verifies the reader is still open even
        // when a previously rendered page can be served directly from RAM.
        _ = try reader.read(offset: 0, count: 0)
    }
}

private final class NativeReadContext {
    let reader: CryptoReader, status: NativeReadStatus?
    init(_ reader: CryptoReader, _ status: NativeReadStatus?) { self.reader = reader; self.status = status }
}

extension OpenFile {
    /// ImageIO may seek directly into encrypted images. Only requested chunks
    /// are authenticated and decoded, not an entire multi-megabyte HEIF/RAW file.
    /// The caller keeps the reader live until ImageIO completes.
    nonisolated func imageSource(status: NativeReadStatus? = nil) -> CGImageSource? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let url { return CGImageSourceCreateWithURL(url as CFURL, options) }
        guard let provider = seekableProvider(status: status) else { return nil }
        return CGImageSourceCreateWithDataProvider(provider, options)
    }

    /// Native consumers can seek without loading or materializing an entire file.
    /// Keep the underlying reader owned by the provider until the consumer releases it.
    nonisolated func seekableProvider(status: NativeReadStatus? = nil) -> CGDataProvider? {
        if let url { return CGDataProvider(url: url as CFURL) }
        guard let reader, reader.size <= UInt64(Int64.max) else { return nil }
        let info = Unmanaged.passRetained(NativeReadContext(reader, status)).toOpaque()
        var callbacks = CGDataProviderDirectCallbacks(version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, position, count in
                guard let info, position >= 0, count > 0 else { return 0 }
                let context = Unmanaged<NativeReadContext>.fromOpaque(info).takeUnretainedValue(), reader = context.reader
                let start = UInt64(position)
                guard start < reader.size else { return 0 }
                let requested = Int(min(UInt64(count), reader.size - start))
                var written = 0
                while written < requested {
                    // One-shot decodes may stop midread. A persistent GIF/PDF
                    // parser must not cache a partial range as EOF merely
                    // because its current presentation task was cancelled.
                    guard context.status != nil || !Task.isCancelled else { return written }
                    let chunk = UInt64(CryptoReader.chunkSize), offset = start + UInt64(written)
                    let amount = min(Int(chunk - offset % chunk), requested - written)
                    // ImageIO owns the destination. Fill it directly rather than
                    // allocating and copying an additional Data for every record.
                    let target = buffer.advanced(by: written).assumingMemoryBound(to: UInt8.self)
                    do {
                        guard try reader.read(offset: offset, into: target, count: amount) == amount else {
                            context.status?.fail(FMError.invalidData); return written
                        }
                    } catch { context.status?.fail(error); return written }
                    written += amount
                }
                return written
            }, releaseInfo: { info in
                if let info { Unmanaged<NativeReadContext>.fromOpaque(info).release() }
            })
        guard let provider = CGDataProvider(directInfo: info, size: off_t(reader.size), callbacks: &callbacks) else {
            Unmanaged<NativeReadContext>.fromOpaque(info).release()
            return nil
        }
        return provider
    }
}
