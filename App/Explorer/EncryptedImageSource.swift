import CoreGraphics
import ImageIO
import Foundation
import FileManagerCore

extension OpenFile {
    /// ImageIO may seek directly into encrypted images. Only requested chunks
    /// are authenticated and decoded, not an entire multi-megabyte HEIF/RAW file.
    /// The caller keeps the reader live until ImageIO completes.
    nonisolated func imageSource() -> CGImageSource? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let url { return CGImageSourceCreateWithURL(url as CFURL, options) }
        guard let provider = seekableProvider() else { return nil }
        return CGImageSourceCreateWithDataProvider(provider, options)
    }

    /// Native consumers can seek without loading or materializing an entire file.
    /// Keep the underlying reader owned by the provider until the consumer releases it.
    nonisolated func seekableProvider() -> CGDataProvider? {
        if let url { return CGDataProvider(url: url as CFURL) }
        guard let reader, reader.size <= UInt64(Int64.max) else { return nil }
        let info = Unmanaged.passRetained(reader).toOpaque()
        var callbacks = CGDataProviderDirectCallbacks(version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, position, count in
                guard let info, position >= 0, count > 0 else { return 0 }
                let reader = Unmanaged<CryptoReader>.fromOpaque(info).takeUnretainedValue()
                let start = UInt64(position)
                guard start < reader.size else { return 0 }
                let requested = Int(min(UInt64(count), reader.size - start))
                var written = 0
                while written < requested {
                    guard !Task.isCancelled else { return written }
                    let chunk = UInt64(CryptoReader.chunkSize), offset = start + UInt64(written)
                    let amount = min(Int(chunk - offset % chunk), requested - written)
                    // ImageIO owns the destination. Fill it directly rather than
                    // allocating and copying an additional Data for every record.
                    let target = buffer.advanced(by: written).assumingMemoryBound(to: UInt8.self)
                    guard (try? reader.read(offset: offset, into: target, count: amount)) == amount else { return written }
                    written += amount
                }
                return written
            }, releaseInfo: { info in
                if let info { Unmanaged<CryptoReader>.fromOpaque(info).release() }
            })
        guard let provider = CGDataProvider(directInfo: info, size: off_t(reader.size), callbacks: &callbacks) else {
            Unmanaged<CryptoReader>.fromOpaque(info).release()
            return nil
        }
        return provider
    }
}
