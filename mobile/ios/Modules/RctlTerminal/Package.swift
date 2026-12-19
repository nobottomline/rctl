// swift-tools-version: 6.0

import Foundation
import PackageDescription

// libghostty-vt is built locally from a pinned commit by
// scripts/build-libghostty-vt.sh (`make deps-mobile`); see docs/TERMINAL.md.
// Without it the manifest stops with that instruction rather than leaving a
// missing-artifact error to explain itself.
let artifact = "../../.derivedData/libghostty-vt/GhosttyVt.xcframework"
let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let artifactPlist = packageDirectory.appendingPathComponent(artifact).appendingPathComponent("Info.plist")
if !FileManager.default.fileExists(atPath: artifactPlist.path) {
    FileHandle.standardError.write(Data("libghostty-vt is not built. Run `make deps-mobile` from the repository root, then build again.\n".utf8))
    exit(1)
}

let package = Package(
    name: "RctlTerminal",
    platforms: [
        .iOS(.v13),
        .macOS(.v13),
    ],
    products: [
        .library(name: "RctlTerminal", targets: ["RctlTerminal"]),
    ],
    targets: [
        .binaryTarget(name: "GhosttyVt", path: artifact),
        .target(name: "RctlTerminal", dependencies: ["GhosttyVt"]),
        .testTarget(name: "RctlTerminalTests", dependencies: ["RctlTerminal"]),
    ]
)
