import Foundation

/// The color of a folder: clear, fresh tones. The first is what every folder has unless the owner chose
/// another, for one folder (`ItemAnnotation.folderTone`) or for all of a library.
public enum FolderTone: String, CaseIterable, Sendable {
    case blue, yellow, sky, lagoon, sage, sand, clay, rose, lavender, slate
    public static let standard = FolderTone.blue
    /// The names stored with folders are older than the colors, and stay.
    public var title: String {
        switch self {
        case .blue: "Blue"
        case .yellow: "Yellow"
        case .sky: "Deep Blue"
        case .lagoon: "Teal"
        case .sage: "Green"
        case .sand: "Orange"
        case .clay: "Red"
        case .rose: "Pink"
        case .lavender: "Purple"
        case .slate: "Gray"
        }
    }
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
