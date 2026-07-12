// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SDCardEraser",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "SDCardEraser")]
)
