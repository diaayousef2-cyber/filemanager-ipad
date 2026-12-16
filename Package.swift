// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "probe", platforms: [.macOS("15.0")], dependencies: [.package(path: "Packages/FileManagerCore")],
  targets: [.executableTarget(name: "probe", dependencies: ["FileManagerCore"], swiftSettings: [.swiftLanguageMode(.v5)])])
