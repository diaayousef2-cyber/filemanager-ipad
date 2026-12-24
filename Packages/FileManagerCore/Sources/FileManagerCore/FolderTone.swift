import Foundation

/// The color of a folder: a few tones that all stay calm. The first is what every folder has unless the owner chose
/// another, for one folder (`ItemAnnotation.folderTone`) or for all of a library.
public enum FolderTone: String, CaseIterable, Sendable {
    case slate, sky, lagoon, sage, sand, clay, rose, lavender
    public static let standard = FolderTone.slate
    public var title: String { rawValue.capitalized }
    /// The folder's own tone, else its library's, else the standard one. A name this version does not know counts as none.
    public static func resolved(own: String?, library: FolderTone?) -> FolderTone { own.flatMap(FolderTone.init(rawValue:)) ?? library ?? standard }
    /// What a stored name may look like, known or not.
    static func storable(_ name: String) -> Bool { (1...32).contains(name.utf8.count) && name.utf8.allSatisfy { (0x61...0x7A).contains($0) || $0 == 0x2D } }
}

/// How the private library shows itself, sealed inside it. Everything is optional: nil is the standard.
public struct LibraryLook: Codable, Equatable, Sendable {
    public var folderTone: String?
    public init(folderTone: String? = nil) { self.folderTone = folderTone }
}
