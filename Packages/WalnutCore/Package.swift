// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WalnutCore",
    platforms: [.macOS(.v13)],
    products: [.library(name: "WalnutCore", targets: ["WalnutCore"])],
    targets: [
        // Built by Scripts/build-libarchive.sh and Scripts/build-7zip.sh
        .binaryTarget(name: "CArchive", path: "Frameworks/CArchive.xcframework"),
        .binaryTarget(name: "SevenZip", path: "Frameworks/SevenZip.xcframework"),
        .target(name: "WalnutCore", dependencies: ["CArchive", "SevenZip"]),
        .testTarget(name: "WalnutCoreTests", dependencies: ["WalnutCore"], resources: [.copy("Fixtures")]),
    ]
)
