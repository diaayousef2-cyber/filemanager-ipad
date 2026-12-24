import Foundation
import ImageIO
import UniformTypeIdentifiers
import FileManagerCore

/// The result of removing metadata. `fileExtension` is set when the image had to be
/// written in another format than it arrived in.
struct StrippedImage: Sendable {
    let data: Data
    let fileExtension: String?
}

/// Re-encoding may hold encoder frames in addition to the current decode. Bound
/// both the biggest frame and total requested work before decoding each frame.
struct ImageReencodeBudget {
    static let frameLimit = 100_000_000
    static let totalLimit = 180_000_000
    private(set) var remaining = totalLimit
    mutating func admit(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, width <= min(Self.frameLimit, remaining) / height else { return false }
        remaining -= width * height
        return true
    }
}

enum ImageTools {

    /// Removes location, camera, date and author metadata while keeping the pixels and
    /// orientation. A lossless rewrite is tried first; when the result still carries private
    /// metadata, the pixels are re-encoded without any. The returned image is always verified.
    static func strippedMetadata(_ data: Data) throws -> StrippedImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) else { throw FMError.invalidData }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { throw FMError.invalidData }
        guard count <= 10_000 else { throw FMError.tooLarge }
        if let copied = losslessCopy(source, type: type),
           try verified(copied, matches: source, strict: true) {
            return StrippedImage(data: copied, fileExtension: nil)
        }
        try Task.checkCancellation()
        let encoded = try reencode(source, type: type)
        guard try verified(encoded.data, matches: source, strict: false) else {
            throw FMError.unsupported("This image could not be shared without its metadata while preserving its frames and layout.")
        }
        return encoded
    }

    // MARK: Writing

    private static func losslessCopy(_ source: CGImageSource, type: CFString) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, type, CGImageSourceGetCount(source), nil) else { return nil }
        var options: [CFString: Any] = [
            kCGImageDestinationMetadata: CGImageMetadataCreateMutable(),
            kCGImageDestinationMergeMetadata: false,
            kCGImageMetadataShouldExcludeGPS: true,
            kCGImageMetadataShouldExcludeXMP: true
        ]
        if let orientation = orientation(source) { options[kCGImageDestinationOrientation] = orientation }
        // CGImageDestinationCopyImageSource writes the destination itself; it must not be finalized.
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, nil), output.length > 0 else { return nil }
        return output as Data
    }

    static func reencode(_ source: CGImageSource, type: CFString) throws -> StrippedImage {
        let count = CGImageSourceGetCount(source)
        let first = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        guard (1...10_000).contains(count) else { throw FMError.tooLarge }
        let writable = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        let original = type as String
        let target: String
        if writable.contains(original) { target = original }
        else if count > 1 { throw FMError.unsupported("Converting this format would lose its animation or pages.") }
        else if (first[kCGImagePropertyHasAlpha] as? Bool) == true { target = UTType.png.identifier }
        else { target = UTType.jpeg.identifier }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, target as CFString, count, nil) else { throw FMError.invalidData }
        let container = properties(source)
        var playback: [CFString: Any] = [:]
        for (dictionary, loop) in [(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFLoopCount),
                                   (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGLoopCount)] {
            if let value = (container[dictionary] as? [CFString: Any])?[loop] as? NSNumber {
                playback[dictionary] = [loop: value]
            }
        }
        if !playback.isEmpty { CGImageDestinationSetProperties(destination, playback as CFDictionary) }
        var budget = ImageReencodeBudget()
        for index in 0..<count {
            try Task.checkCancellation()
            try autoreleasepool {
                let frame = properties(source, at: index)
                guard let width = dimension(frame[kCGImagePropertyPixelWidth]), let height = dimension(frame[kCGImagePropertyPixelHeight]),
                      budget.admit(width: width, height: height) else { throw FMError.tooLarge }
                guard let image = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw FMError.invalidData }
                var safe: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
                if let value = frame[kCGImagePropertyOrientation] as? NSNumber { safe[kCGImagePropertyOrientation] = value }
                // Copy timing only, never a whole source metadata dictionary.
                for (dict, delay, raw) in [(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime),
                                           (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGUnclampedDelayTime)] {
                    if let values = frame[dict] as? [CFString: Any] {
                        var timing: [CFString: Any] = [:]
                        for key in [delay, raw] { if let n = values[key] as? NSNumber { timing[key] = n } }
                        if !timing.isEmpty { safe[dict] = timing }
                    }
                }
                CGImageDestinationAddImage(destination, image, safe as CFDictionary)
            }
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(destination) else { throw FMError.invalidData }
        let ext = target == original ? nil : UTType(target)?.preferredFilenameExtension
        return StrippedImage(data: output as Data, fileExtension: ext)
    }

    private static func orientation(_ source: CGImageSource) -> NSNumber? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyOrientation] as? NSNumber
    }

    // MARK: Verification

    private static func properties(_ source: CGImageSource, at index: Int? = nil) -> [CFString: Any] {
        if let index { return CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:] }
        return CGImageSourceCopyProperties(source, nil) as? [CFString: Any] ?? [:]
    }
    private static func dimension(_ value: Any?) -> Int? {
        (value as? NSNumber).flatMap { Int(exactly: $0.doubleValue) }.flatMap { $0 > 0 ? $0 : nil }
    }
    /// The container and ALL pages must be clean. Check display properties
    /// alongside privacy in one pass so no frame can be silently dropped.
    private static func verified(_ data: Data, matches source: CGImageSource, strict: Bool) throws -> Bool {
        try Task.checkCancellation()
        guard let output = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return false }
        let count = CGImageSourceGetCount(source)
        guard count == CGImageSourceGetCount(output) else { return false }
        let before = properties(source), after = properties(output)
        guard clean(after, strict: strict) else { return false }
        if count > 1 {
            for (dict, key) in [(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFLoopCount), (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGLoopCount)] {
                let original = (before[dict] as? [CFString: Any])?[key] as? NSNumber
                let result = (after[dict] as? [CFString: Any])?[key] as? NSNumber
                if original != result { return false }
            }
        }
        for index in 0..<count {
            try Task.checkCancellation()
            let a = properties(source, at: index), b = properties(output, at: index)
            guard clean(b, strict: strict) else { return false }
            for dimensionKey in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight] {
                guard let n = dimension(a[dimensionKey]), dimension(b[dimensionKey]) == n else { return false }
            }
            guard (dimension(a[kCGImagePropertyOrientation]) ?? 1) == (dimension(b[kCGImagePropertyOrientation]) ?? 1) else { return false }
            if count > 1 {
                for (dict, delay, raw) in [(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime),
                                           (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGUnclampedDelayTime)] {
                    func seconds(_ props: [CFString: Any]) -> Double? {
                        guard let values = props[dict] as? [CFString: Any] else { return nil }
                        return ((values[raw] ?? values[delay]) as? NSNumber)?.doubleValue
                    }
                    if let original = seconds(a) {
                        guard let result = seconds(b), original.isFinite, result.isFinite, abs(original - result) <= 0.001 else { return false }
                    }
                }
            }
        }
        return true
    }
    private static func clean(_ properties: [CFString: Any], strict: Bool) -> Bool {
        guard !hasPrivateMetadata(properties) else { return false }
        guard strict else { return true }
        if let exif = properties[kCGImagePropertyExifDictionary] as? [String: Any],
           exif.keys.contains(where: { !layoutExifKeys.contains($0) }) { return false }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [String: Any],
           tiff.keys.contains(where: { !layoutTIFFKeys.contains($0) }) { return false }
        return true
    }
    static func hasPrivateMetadata(_ properties: [CFString: Any]) -> Bool {
        // Probe ImageIO keys directly: no shared non-Sendable CF objects or per-frame bridging.
        if properties[kCGImagePropertyGPSDictionary] != nil ||
            properties[kCGImagePropertyIPTCDictionary] != nil ||
            properties[kCGImagePropertyMakerAppleDictionary] != nil ||
            properties[kCGImagePropertyExifAuxDictionary] != nil ||
            properties[kCGImagePropertyMakerCanonDictionary] != nil ||
            properties[kCGImagePropertyMakerNikonDictionary] != nil ||
            properties[kCGImagePropertyMakerFujiDictionary] != nil ||
            properties[kCGImagePropertyMakerOlympusDictionary] != nil ||
            properties[kCGImagePropertyMakerPentaxDictionary] != nil ||
            properties[kCGImagePropertyMakerMinoltaDictionary] != nil ||
            properties[kCGImageProperty8BIMDictionary] != nil ||
            properties[kCGImagePropertyCIFFDictionary] != nil ||
            properties[kCGImagePropertyDNGDictionary] != nil { return true }
        if let exif = properties[kCGImagePropertyExifDictionary] as? [String: Any],
           exif.keys.contains(where: { privateExifKeys.contains($0) }) { return true }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [String: Any],
           tiff.keys.contains(where: { privateTIFFKeys.contains($0) }) { return true }
        if let png = properties[kCGImagePropertyPNGDictionary] as? [String: Any],
           png.keys.contains(where: { privatePNGKeys.contains($0) }) { return true }
        return false
    }
    private static let privateExifKeys: Set<String> = Set([
        kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifSubsecTime,
        kCGImagePropertyExifSubsecTimeOriginal, kCGImagePropertyExifSubsecTimeDigitized, kCGImagePropertyExifOffsetTime,
        kCGImagePropertyExifOffsetTimeOriginal, kCGImagePropertyExifOffsetTimeDigitized, kCGImagePropertyExifBodySerialNumber,
        kCGImagePropertyExifCameraOwnerName, kCGImagePropertyExifLensMake, kCGImagePropertyExifLensModel,
        kCGImagePropertyExifLensSerialNumber, kCGImagePropertyExifLensSpecification, kCGImagePropertyExifUserComment,
        kCGImagePropertyExifMakerNote, kCGImagePropertyExifImageUniqueID, kCGImagePropertyExifSubjectArea,
        kCGImagePropertyExifSubjectLocation
    ].map { $0 as String })
    private static let privateTIFFKeys: Set<String> = Set([
        kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFSoftware, kCGImagePropertyTIFFDateTime,
        kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright, kCGImagePropertyTIFFHostComputer,
        kCGImagePropertyTIFFImageDescription, kCGImagePropertyTIFFDocumentName
    ].map { $0 as String })
    private static let privatePNGKeys: Set<String> = Set([
        kCGImagePropertyPNGAuthor, kCGImagePropertyPNGComment, kCGImagePropertyPNGCopyright, kCGImagePropertyPNGCreationTime,
        kCGImagePropertyPNGDescription, kCGImagePropertyPNGDisclaimer, kCGImagePropertyPNGModificationTime,
        kCGImagePropertyPNGSoftware, kCGImagePropertyPNGSource, kCGImagePropertyPNGTitle, kCGImagePropertyPNGWarning
    ].map { $0 as String })
    /// EXIF and TIFF entries that only describe the pixel layout.
    private static let layoutExifKeys: Set<String> = Set([
        kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension, kCGImagePropertyExifColorSpace,
        kCGImagePropertyExifVersion, kCGImagePropertyExifFlashPixVersion, kCGImagePropertyExifComponentsConfiguration
    ].map { $0 as String })
    private static let layoutTIFFKeys: Set<String> = Set([
        kCGImagePropertyTIFFOrientation, kCGImagePropertyTIFFXResolution, kCGImagePropertyTIFFYResolution,
        kCGImagePropertyTIFFResolutionUnit, kCGImagePropertyTIFFPhotometricInterpretation, kCGImagePropertyTIFFCompression,
        kCGImagePropertyTIFFTileWidth, kCGImagePropertyTIFFTileLength
    ].map { $0 as String })
}
