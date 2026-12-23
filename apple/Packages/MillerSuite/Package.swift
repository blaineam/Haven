// swift-tools-version: 6.0
// In-repo copy of MillerSuite from github.com/blaineam/ark at 2cfe110 (sources only; its tests run in ark).
// Refresh with Scripts/sync-miller-suite.sh; do not edit here.
import PackageDescription

let package = Package(
    name: "MillerSuite",
    defaultLocalization: "en",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17), .watchOS(.v10), .visionOS(.v1)],
    products: [.library(name: "MillerSuite", targets: ["MillerSuite"])],
    targets: [
        .target(name: "MillerSuite", resources: [.process("Resources")]),
    ]
)
