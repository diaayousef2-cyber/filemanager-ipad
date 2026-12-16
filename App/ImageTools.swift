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

enum ImageTools {
    /// Decoding larger images to re-encode them would need too much memory.
    static let maximumPixels = 400_000_000

    /// Removes location, camera, date and author metadata while keeping the pixels and
    /// orientation. A lossless rewrite is tried first; when the result still carries private
    /// metadata, the pixels are re-encoded without any. The returned image is always verified.
    static func strippedMetadata(_ data: Data) throws -> StrippedImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source), CGImageSourceGetCount(source) > 0 else { throw FMError.invalidData }
        if let copied = losslessCopy(source, type: type), let check = CGImageSourceCreateWithData(copied as CFData, nil),
           !hasAnyIdentifyingMetadata(check) {
            return StrippedImage(data: copied, fileExtension: nil)
        }
        let encoded = try reencode(source, type: type)
        guard let check = CGImageSourceCreateWithData(encoded.data as CFData, nil), !hasPrivateMetadata(check) else {
            throw FMError.unsupported("Location and camera details could not be removed from this image, so it was not shared.")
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

    private static func reencode(_ source: CGImageSource, type: CFString) throws -> StrippedImage {
        let count = CGImageSourceGetCount(source)
        let first = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = (first[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (first[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard width > 0, height > 0, width.multipliedReportingOverflow(by: height).partialValue <= maximumPixels,
              !width.multipliedReportingOverflow(by: height).overflow else { throw FMError.tooLarge }
        let writable = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        let original = type as String
        let target: String
        if writable.contains(original) { target = original }
        else if (first[kCGImagePropertyHasAlpha] as? Bool) == true { target = UTType.png.identifier }
        else { target = UTType.jpeg.identifier }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, target as CFString, count, nil) else { throw FMError.invalidData }
        for index in 0..<count {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw FMError.invalidData }
            let frame = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
            var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
            if let value = frame[kCGImagePropertyOrientation] { properties[kCGImagePropertyOrientation] = value }
            // Animation timing is display data, not personal data.
            if let gif = frame[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                var timing: [CFString: Any] = [:]
                for key in [kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFLoopCount] { timing[key] = gif[key] }
                properties[kCGImagePropertyGIFDictionary] = timing
            }
            if let png = frame[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
                var timing: [CFString: Any] = [:]
                for key in [kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGLoopCount] { timing[key] = png[key] }
                if !timing.isEmpty { properties[kCGImagePropertyPNGDictionary] = timing }
            }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw FMError.invalidData }
        let ext = target == original ? nil : UTType(target)?.preferredFilenameExtension
        return StrippedImage(data: output as Data, fileExtension: ext)
    }

    private static func orientation(_ source: CGImageSource) -> NSNumber? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyOrientation] as? NSNumber
    }

    // MARK: Verification

    /// Strict check for the lossless path: only layout data may remain.
    static func hasAnyIdentifyingMetadata(_ source: CGImageSource) -> Bool {
        for index in 0..<CGImageSourceGetCount(source) {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] ?? [:]
            if hasPrivateMetadata(properties) { return true }
            if let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any],
               exif.keys.contains(where: { !layoutExifKeys.contains($0) }) { return true }
            if let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any],
               tiff.keys.contains(where: { !layoutTIFFKeys.contains($0) }) { return true }
        }
        return false
    }
    /// Lenient check for re-encoded output: encoders add layout EXIF, never these.
    static func hasPrivateMetadata(_ source: CGImageSource) -> Bool {
        (0..<CGImageSourceGetCount(source)).contains { index in
            hasPrivateMetadata(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] ?? [:])
        }
    }
    static func hasPrivateMetadata(_ properties: [String: Any]) -> Bool {
        for key in privateDictionaries where properties[key] != nil { return true }
        if let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any],
           exif.keys.contains(where: { privateExifKeys.contains($0) }) { return true }
        if let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any],
           tiff.keys.contains(where: { privateTIFFKeys.contains($0) }) { return true }
        if let png = properties[kCGImagePropertyPNGDictionary as String] as? [String: Any],
           png.keys.contains(where: { privatePNGKeys.contains($0) }) { return true }
        return false
    }
    private static let privateDictionaries: [String] = [
        kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary, kCGImagePropertyMakerAppleDictionary,
        kCGImagePropertyExifAuxDictionary, kCGImagePropertyMakerCanonDictionary, kCGImagePropertyMakerNikonDictionary,
        kCGImagePropertyMakerFujiDictionary, kCGImagePropertyMakerOlympusDictionary, kCGImagePropertyMakerPentaxDictionary,
        kCGImagePropertyMakerMinoltaDictionary, kCGImageProperty8BIMDictionary, kCGImagePropertyCIFFDictionary, kCGImagePropertyDNGDictionary
    ].map { $0 as String }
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
