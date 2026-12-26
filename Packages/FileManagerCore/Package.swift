// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FileManagerCore",
    platforms: [.iOS("27.0"), .macOS(.v15)],
    products: [.library(name: "FileManagerCore", targets: ["FileManagerCore"])],
    targets: [
        .target(name: "CGuard", publicHeadersPath: "include"),
        .target(name: "FileManagerCore", dependencies: ["CGuard"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "FileManagerCoreTests", dependencies: ["FileManagerCore", "CGuard"], resources: [.copy("Fixtures")])
    ]
)
